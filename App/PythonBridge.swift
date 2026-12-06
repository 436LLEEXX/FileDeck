import Foundation

/// 内嵌 Python 运行时的宿主封装。
///
/// 分工：
/// - Swift 只负责「启动 / 调用 / 取回一段 JSON 文本」，不做对象封送；
/// - 真正的逻辑（yt-dlp 适配）在 `Resources/python/app/bilisave/extract.py`，
///   所有返回值都是 `json.dumps(...)` 的字符串，Swift 侧直接 `JSONDecoder`。
///
/// 线程模型：CPython 的 GIL 是全局的，但这里只用单解释器单线程调用，
/// 通过 `lock` 串行化，避免并发进入 Python。
enum PythonBridge {

    private(set) static var isReady = false
    private static let lock = NSLock()

    /// 运行时根目录（bundle 内的 `python/`）
    private(set) static var homePath: String?

    /// 启动运行时。返回值用于在设置页/日志里展示诊断信息。
    @discardableResult
    static func bootstrap() -> (ok: Bool, detail: String) {
        lock.lock()
        defer { lock.unlock() }
        return bootstrapLocked()
    }

    private static func bootstrapLocked() -> (ok: Bool, detail: String) {
        if isReady { return (true, "already initialised") }

        guard let resourceURL = Bundle.main.resourceURL else {
            return (false, "Bundle 没有 resourceURL")
        }
        let pythonHome = resourceURL.appendingPathComponent("python").path
        guard FileManager.default.fileExists(atPath: pythonHome) else {
            return (false, "缺少 python 运行时目录：\(pythonHome)")
        }

        // Python 需要知道标准库在哪；iOS 上不能依赖系统路径。
        // 顺序即优先级：标准库 → 第三方 vendored → 自己的代码。
        let stdlib = "\(pythonHome)/lib/python3.14"
        let sitePackages = "\(stdlib)/site-packages"
        let ownCode = "\(pythonHome)/app"

        // C 扩展按架构分目录共存（dynload-device / dynload-sim）。CPython 按
        // `_imp.extension_suffixes()` 匹配文件名后缀，后缀不匹配的会被忽略，
        // 所以两条路径都挂上、运行时不需要做任何切换。
        let dynloads = ["\(stdlib)/dynload-device", "\(stdlib)/dynload-sim"]
        let searchPaths = [stdlib, sitePackages, ownCode] + dynloads

        setenv("PYTHONHOME", pythonHome, 1)
        setenv("PYTHONPATH", searchPaths.joined(separator: ":"), 1)
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1)
        setenv("PYTHONUTF8", "1", 1)
        setenv("PYTHONNOUSERSITE", "1", 1)
        setenv("PYTHONUNBUFFERED", "1", 1)
        // yt-dlp / requests 走 certifi；iOS 上没有系统 CA 目录，不设就会全链路证书失败
        let caBundle = "\(sitePackages)/certifi/cacert.pem"
        if FileManager.default.fileExists(atPath: caBundle) {
            setenv("SSL_CERT_FILE", caBundle, 1)
            setenv("REQUESTS_CA_BUNDLE", caBundle, 1)
        }
        // yt-dlp 的默认缓存目录在 iOS 上不可写
        setenv("XDG_CACHE_HOME", NSTemporaryDirectory(), 1)

        Py_Initialize()
        guard Py_IsInitialized() != 0 else {
            return (false, "Py_Initialize 失败")
        }

        let version = String(cString: Py_GetVersion())

        // Py_Initialize 之后**当前线程持有 GIL 且永不释放**。解析要放到后台线程，
        // 那边用 PyGILState_Ensure 拿锁就永远等不到——表现为调用卡死不返回。
        // 所以初始化完必须显式 SaveThread 交出 GIL；之后所有入口都走 Ensure/Release。
        PyEval_SaveThread()

        isReady = true
        homePath = pythonHome
        AppLog.info(AppLog.app, "Python 运行时已启动：\(version)；home=\(pythonHome)")
        return (true, version)
    }

    /// 执行一段 Python 代码。失败时把 CPython 的 traceback 打到 stderr（走 App 日志）。
    @discardableResult
    static func run(_ code: String) -> (ok: Bool, detail: String) {
        lock.lock()
        defer { lock.unlock() }
        guard isReady || bootstrapLocked().ok else {
            return (false, "运行时未就绪")
        }
        let gil = PyGILState_Ensure()
        defer { PyGILState_Release(gil) }
        let result = PyRun_SimpleString(code)
        return (result == 0, result == 0 ? "ok" : "返回码 \(result)")
    }

    /// 取一个表达式的值（字符串形式），主要用于调试
    static func evaluate(_ expression: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard isReady || bootstrapLocked().ok else { return nil }
        let gil = PyGILState_Ensure()
        defer { PyGILState_Release(gil) }
        guard let mainModule = PyImport_AddModule("__main__") else { return nil }
        guard let globals = PyModule_GetDict(mainModule) else { return nil }

        guard let value = PyRun_String(expression, 256 /* Py_eval_input */, globals, globals) else {
            PyErr_Print()
            return nil
        }
        defer { Py_DecRef(value) }

        guard let cString = PyUnicode_AsUTF8(value) else {
            PyErr_Clear()
            return nil
        }
        return String(cString: cString)
    }

    /// 调用内嵌包里的一个函数，参数只能是字符串，返回值必须是字符串。
    ///
    /// 约定：Python 侧函数用 `json.dumps` 返回，Swift 侧拿到的就是一段 JSON 文本。
    /// 这样跨语言的边界只有一个：`String`。
    ///
    /// 注意：解释器是在主线程初始化的，而解析要放到后台线程跑（否则会卡住界面）。
    /// 从非初始化线程进入 CPython 必须 `PyGILState_Ensure`，否则会死锁在 GIL 上，
    /// 表现为「调用永远不返回」。
    static func call(module: String, function: String, args: [String] = []) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard isReady || bootstrapLocked().ok else { return nil }

        let gil = PyGILState_Ensure()
        defer { PyGILState_Release(gil) }

        guard let mod = PyImport_ImportModule(module) else {
            AppLog.error(AppLog.app, "Python 导入失败：\(module)")
            PyErr_Print()
            return nil
        }
        defer { Py_DecRef(mod) }

        guard let fn = PyObject_GetAttrString(mod, function) else {
            AppLog.error(AppLog.app, "Python 找不到函数：\(module).\(function)")
            PyErr_Print()
            return nil
        }
        defer { Py_DecRef(fn) }

        guard let tuple = PyTuple_New(args.count) else { return nil }
        for (index, value) in args.enumerated() {
            guard let item = PyUnicode_FromString(value) else {
                Py_DecRef(tuple)
                PyErr_Print()
                return nil
            }
            // PyTuple_SetItem 会「偷走」引用，不需要再 DecRef
            PyTuple_SetItem(tuple, index, item)
        }
        defer { Py_DecRef(tuple) }

        guard let result = PyObject_CallObject(fn, tuple) else {
            AppLog.error(AppLog.app, "Python 调用异常：\(module).\(function)")
            PyErr_Print()
            return nil
        }
        defer { Py_DecRef(result) }

        guard let cString = PyUnicode_AsUTF8(result) else {
            PyErr_Print()
            return nil
        }
        return String(cString: cString)
    }
}
