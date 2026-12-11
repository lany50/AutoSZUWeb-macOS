#pragma once

// 嵌入模式下，状态变化时发布 runtime-status.json（0600）；无变化时每 30 秒更新心跳。
namespace RuntimeStatus
{
    // 启动状态发布线程（幂等）。第一次调用后持续运行到进程退出。
    void StartPublisher();
}
