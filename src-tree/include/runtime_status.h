#pragma once

// 嵌入宿主 App 时，把常驻循环的运行状态周期性写入 data 目录下的
// runtime-status.json（0600），供宿主读取实时状态。只在嵌入模式启用。
namespace RuntimeStatus
{
    // 启动状态发布线程（幂等）。第一次调用后持续运行到进程退出。
    void StartPublisher();
}
