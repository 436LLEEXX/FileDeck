# 构建 33 更新 / Build 33 changes

## 简体中文

- 平台视频下载保存恢复记录。重启后可继续获取缺失的音轨或视频轨，再合并入库。切到后台时，正在进行的前台分段被取消，改用系统下载，可能从头传输。
- 相册报错 3302 时先尝试无损重封装。如果相册仍拒绝导入，再重编码导入副本，保留 FileDeck 内原文件。
- 下载总量未知时，灵动岛显示不确定进度。封装期间不提前显示 100%。
- 删除最后一个视频时，仅在 FileDeck 生成的平台下载目录内清理匹配的封面和详情文件。

模拟器通过两种双轨恢复测试，覆盖两轨已落盘以及重新拉取缺失音轨。两个输出均包含音轨和视频轨。模拟器也通过了从文件列表保存测试视频到相册的回归。真机长时间锁屏、真实平台下载、原报错视频的相册导入，以及本轮灵动岛和删除行为仍待复测。HLS 导出和 BT 继续受 iOS 后台执行条件限制。

## English

- Platform video downloads save a recovery record. After relaunch, FileDeck can fetch a missing track and merge the tracks into one file. Moving to the background cancels active foreground segments and switches to a system download, which may restart the transfer.
- For Photos error 3302, FileDeck tries a lossless remux first. If Photos still rejects the file, FileDeck re-encodes a copy and retries the import. The original remains in FileDeck.
- Dynamic Island shows indeterminate progress when the total size is unknown and avoids showing 100% during muxing.
- Deleting the last video removes matching cover and details files only within a platform download folder created by FileDeck.

Simulator tests covered recovery with both tracks on disk and recovery by downloading a missing audio track. Both outputs contained video and audio. Saving a test video from the Files list to Photos also passed in the simulator. Extended device lock, live platform downloads, Photos import of the original failing video, and this build’s Dynamic Island and deletion behavior still need device regression testing. HLS export and BitTorrent remain subject to iOS background execution limits.
