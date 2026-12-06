#ifndef BILISAVE_RQBIT_H
#define BILISAVE_RQBIT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * BiliSave Pro 的 BT 引擎（librqbit）FFI。
 * 约定：字符串参数一律 UTF-8；返回的 char* 用 bt_string_free 释放。
 */

/* 初始化引擎。data_dir 为下载目录。返回 0 表示成功，<0 失败。幂等。 */
int bt_init(const char *data_dir);

/* 带限速的初始化。down_bps / up_bps 为字节/秒，0 表示不限速。 */
int bt_init_ex(const char *data_dir, uint32_t down_bps, uint32_t up_bps);

/* 取文件在本地的绝对路径（分享/导出用）。不存在时返回空串。 */
char *bt_file_path(size_t id, size_t file_id);

/* 设置任务只下载哪些文件（其余跳过）。files_json 形如 "[0,2,5]"；"[]" 表示全下。 */
int bt_set_only_files(size_t id, const char *files_json);

/* 进程退出时调用（当前实现为空操作，runtime 随进程回收）。 */
void bt_shutdown(void);

/* 添加磁力链接。异步：立即返回 {"ok":true,"data":{"job":"..."}}。
 * 元数据解析在后台进行，用 bt_list 轮询。 */
char *bt_add_magnet(const char *magnet);
int bt_cancel_job(const char *key);

/* 添加 .torrent 文件（按路径读取）。同步返回 {"ok":true,"data":{"id":N}}。 */
char *bt_add_file(const char *path);

/* 列出所有任务与进行中的 add 作业，返回 JSON。 */
char *bt_list(void);

/* 暂停 / 恢复 / 删除（delete_files 非 0 时删文件）。返回 0 成功。 */
int bt_prioritize_file(size_t id, size_t file_id);
void bt_clear_priority(size_t id);
int bt_pause(size_t id);
int bt_resume(size_t id);
int bt_delete(size_t id, int delete_files);

/* 列出任务里的文件（id/name/size），返回 JSON。 */
char *bt_files(size_t id);

/* 启动本地流式服务（只监听 127.0.0.1），返回端口号，失败返回负数。 */
int bt_http_start(void);

/* 取某个文件的播放 URL（http://127.0.0.1:port/stream/id/file_id）。 */
char *bt_http_url(size_t id, size_t file_id);

/* 取最近一次失败原因（可读文本）。调用方负责 bt_string_free。 */
char *bt_last_error(void);

/* 释放 bt_* 返回的字符串。 */
void bt_string_free(char *p);

#ifdef __cplusplus
}
#endif

#endif
