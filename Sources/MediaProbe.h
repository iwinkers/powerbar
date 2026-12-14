#ifndef MEDIA_PROBE_H
#define MEDIA_PROBE_H

typedef struct {
    int hasStats;
    int hasSMART;
    char wholeDisk[32];
    long long diskBytes;
    unsigned long long bytesRead;        // 本次开机累计（IOKit 驱动统计）
    unsigned long long bytesWritten;
    unsigned char criticalWarning;
    unsigned int temperatureKelvin;
    unsigned char availableSpare;
    unsigned char percentageUsed;        // 已消耗寿命百分比
    unsigned long long dataReadBytes;    // 出厂至今累计读取
    unsigned long long dataWrittenBytes; // 出厂至今累计写入
    unsigned long long powerCycles;
    unsigned long long powerOnHours;
    unsigned long long unsafeShutdowns;
    unsigned long long mediaErrors;
} PBDiskInfo;

int pb_disk_info(const char *bsd, PBDiskInfo *out);

// 网络速率（字节/秒）：返回自上次调用以来的平均上传 / 下载流量，首次调用为 0
void pb_net_rate(double *upBytesPerSec, double *downBytesPerSec);

#endif
