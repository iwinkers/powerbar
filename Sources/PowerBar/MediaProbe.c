// MediaProbe.c —— 通过 BSD 名解析磁盘 IO 统计 + NVMe SMART
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <CoreFoundation/CoreFoundation.h>
#include <string.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_var.h>
#include <net/if_dl.h>
#include <sys/time.h>
#include "MediaProbe.h"

// Apple 控制器上报的数据单元实测为 512000 字节：写入 400MB 时该字段增长
// 正好是驱动统计字节数的 1/1000，故按 512000 计（写大文件与读回均验证过）。
#define PB_DATA_UNIT 512000ULL

static bool cfBool(io_registry_entry_t e, CFStringRef key, bool def) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(e, key, NULL, 0);
    bool r = def;
    if (v) { if (CFGetTypeID(v) == CFBooleanGetTypeID()) r = CFBooleanGetValue(v); CFRelease(v); }
    return r;
}

static CFTypeRef prop(io_registry_entry_t e, CFStringRef key) {
    return IORegistryEntryCreateCFProperty(e, key, NULL, 0);
}

static io_registry_entry_t parentOf(io_registry_entry_t e) {
    io_registry_entry_t p = 0;
    if (IORegistryEntryGetParentEntry(e, kIOServicePlane, &p) != kIOReturnSuccess) return 0;
    return p;
}

static io_registry_entry_t ascendToWhole(io_registry_entry_t media) {
    io_registry_entry_t cur = media; IOObjectRetain(cur);
    for (int i = 0; i < 20; i++) {
        if (cfBool(cur, CFSTR("Whole"), false)) return cur;
        io_registry_entry_t p = parentOf(cur);
        IOObjectRelease(cur);
        if (!p) return 0;
        cur = p;
    }
    if (cur) IOObjectRelease(cur);
    return 0;
}

static bool readStats(io_registry_entry_t start, unsigned long long *rd, unsigned long long *wr) {
    io_registry_entry_t cur = start; IOObjectRetain(cur);
    for (int i = 0; i < 10; i++) {
        CFTypeRef st = prop(cur, CFSTR("Statistics"));
        if (st) {
            bool ok = false;
            if (CFGetTypeID(st) == CFDictionaryGetTypeID()) {
                CFDictionaryRef d = (CFDictionaryRef)st;
                CFNumberRef r = (CFNumberRef)CFDictionaryGetValue(d, CFSTR("Bytes (Read)"));
                CFNumberRef w = (CFNumberRef)CFDictionaryGetValue(d, CFSTR("Bytes (Write)"));
                long long rv = 0, wv = 0;
                if (r && CFNumberGetValue(r, kCFNumberSInt64Type, &rv)) { *rd = (unsigned long long)rv; ok = true; }
                if (w && CFNumberGetValue(w, kCFNumberSInt64Type, &wv)) { *wr = (unsigned long long)wv; ok = ok || true; }
            }
            CFRelease(st);
            if (ok) { IOObjectRelease(cur); return true; }
            IOObjectRelease(cur); return false;
        }
        io_registry_entry_t p = parentOf(cur);
        IOObjectRelease(cur);
        if (!p) return false;
        cur = p;
    }
    IOObjectRelease(cur);
    return false;
}

static io_registry_entry_t smartNodeFrom(io_registry_entry_t start) {
    io_registry_entry_t cur = start; IOObjectRetain(cur);
    for (int i = 0; i < 14; i++) {
        if (cfBool(cur, CFSTR("NVMe SMART Capable"), false)) return cur;
        io_registry_entry_t p = parentOf(cur);
        IOObjectRelease(cur);
        if (!p) return 0;
        cur = p;
    }
    IOObjectRelease(cur);
    return 0;
}

int pb_disk_info(const char *bsd, PBDiskInfo *out) {
    memset(out, 0, sizeof(*out));
    if (!bsd || !*bsd) return -1;
    CFMutableDictionaryRef match = IOServiceMatching("IOMedia");
    CFStringRef name = CFStringCreateWithCString(NULL, bsd, kCFStringEncodingUTF8);
    CFDictionarySetValue(match, CFSTR("BSD Name"), name);
    CFRelease(name);
    io_service_t media = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!media) return -2;

    io_registry_entry_t whole = ascendToWhole(media);
    IOObjectRelease(media);
    if (!whole) return -3;

    CFTypeRef wname = prop(whole, CFSTR("BSD Name"));
    if (wname) {
        if (CFGetTypeID(wname) == CFStringGetTypeID())
            CFStringGetCString((CFStringRef)wname, out->wholeDisk, sizeof(out->wholeDisk), kCFStringEncodingUTF8);
        CFRelease(wname);
    }
    int64_t sz = 0;
    CFTypeRef s = prop(whole, CFSTR("Size"));
    if (s) { if (CFGetTypeID(s) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)s, kCFNumberSInt64Type, &sz); CFRelease(s); }
    out->diskBytes = sz;
    out->hasStats = readStats(whole, &out->bytesRead, &out->bytesWritten) ? 1 : 0;

    io_registry_entry_t sn = smartNodeFrom(whole);
    IOObjectRelease(whole);
    if (sn) {
        IOCFPlugInInterface **plugin = NULL; SInt32 score = 0;
        if (IOCreatePlugInInterfaceForService(sn, kIONVMeSMARTUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score) == kIOReturnSuccess && plugin) {
            IONVMeSMARTInterface **itf = NULL;
            if ((*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID), (void **)&itf) == kIOReturnSuccess && itf) {
                NVMeSMARTData d; memset(&d, 0, sizeof(d));
                if ((*itf)->SMARTReadData(itf, &d) == kIOReturnSuccess) {
                    out->hasSMART = 1;
                    out->criticalWarning = d.CRITICAL_WARNING;
                    out->temperatureKelvin = d.TEMPERATURE;
                    out->availableSpare = d.AVAILABLE_SPARE;
                    out->percentageUsed = d.PERCENTAGE_USED;
                    out->dataReadBytes = ((unsigned long long)d.DATA_UNITS_READ[0] + ((unsigned long long)d.DATA_UNITS_READ[1] << 32)) * PB_DATA_UNIT;
                    out->dataWrittenBytes = ((unsigned long long)d.DATA_UNITS_WRITTEN[0] + ((unsigned long long)d.DATA_UNITS_WRITTEN[1] << 32)) * PB_DATA_UNIT;
                    out->powerCycles = (unsigned long long)d.POWER_CYCLES[0] + ((unsigned long long)d.POWER_CYCLES[1] << 32);
                    out->powerOnHours = (unsigned long long)d.POWER_ON_HOURS[0] + ((unsigned long long)d.POWER_ON_HOURS[1] << 32);
                    out->unsafeShutdowns = (unsigned long long)d.UNSAFE_SHUTDOWNS[0] + ((unsigned long long)d.UNSAFE_SHUTDOWNS[1] << 32);
                    out->mediaErrors = (unsigned long long)d.MEDIA_ERRORS[0] + ((unsigned long long)d.MEDIA_ERRORS[1] << 32);
                }
                (*itf)->Release(itf);
            }
            IODestroyPlugInInterface(plugin);
        }
        IOObjectRelease(sn);
    }
    return 0;
}

// MARK: - 网络速率

#define PB_NET_MAX_IF 8

void pb_net_rate(double *upBytesPerSec, double *downBytesPerSec)
{
    // 网卡计数器是 32 位；保留上次原始值与 64 位累计基准，回绕时补 2^32，负差钳到 0
    static struct { char name[16]; uint32_t lastIn; uint32_t lastOut; uint64_t cumIn; uint64_t cumOut; int valid; } tab[PB_NET_MAX_IF];
    static int tabCount = 0;
    static struct timeval lastT = {0, 0};

    uint64_t up = 0, down = 0;

    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
            if (!p->ifa_addr || p->ifa_addr->sa_family != AF_LINK || !p->ifa_data) continue;
            if (!(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
            if (strncmp(p->ifa_name, "en", 2) != 0) continue;   // 只看 en0 / en1 等物理网卡

            const struct if_data *d = (const struct if_data *)p->ifa_data;
            uint32_t curIn = (uint32_t)d->ifi_ibytes;
            uint32_t curOut = (uint32_t)d->ifi_obytes;   // 32 位计数器，结合回绕补到 64 位累计

            int slot = -1;
            for (int i = 0; i < tabCount; i++) {
                if (strncmp(tab[i].name, p->ifa_name, 16) == 0) { slot = i; break; }
            }
            if (slot < 0 && tabCount < PB_NET_MAX_IF) {
                slot = tabCount++;
                strncpy(tab[slot].name, p->ifa_name, 15);
                tab[slot].name[15] = '\0';
                tab[slot].valid = 0;
            }
            if (slot < 0) continue;

            if (tab[slot].valid) {
                uint64_t baseIn = tab[slot].cumIn - tab[slot].lastIn + curIn;
                uint64_t baseOut = tab[slot].cumOut - tab[slot].lastOut + curOut;
                // 32 位回绕一圈：新值小于上次原始值，累计基准补 2^32
                if (curIn < tab[slot].lastIn) baseIn += 0x100000000ULL;
                if (curOut < tab[slot].lastOut) baseOut += 0x100000000ULL;
                int64_t dIn = (int64_t)(baseIn - tab[slot].cumIn);
                int64_t dOut = (int64_t)(baseOut - tab[slot].cumOut);
                down += dIn > 0 ? (uint64_t)dIn : 0;
                up += dOut > 0 ? (uint64_t)dOut : 0;
                tab[slot].cumIn = baseIn;
                tab[slot].cumOut = baseOut;
            } else {
                tab[slot].cumIn = curIn;
                tab[slot].cumOut = curOut;
                tab[slot].valid = 1;
            }
            tab[slot].lastIn = curIn;
            tab[slot].lastOut = curOut;
        }
        freeifaddrs(ifa);
    }

    struct timeval now;
    gettimeofday(&now, NULL);
    double dt = 0.0;
    if (lastT.tv_sec || lastT.tv_usec) {
        dt = (double)(now.tv_sec - lastT.tv_sec) + (double)(now.tv_usec - lastT.tv_usec) / 1e6;
    }
    lastT = now;

    if (dt > 0.05) {
        *upBytesPerSec = (double)up / dt;
        *downBytesPerSec = (double)down / dt;
    } else {
        *upBytesPerSec = 0.0;
        *downBytesPerSec = 0.0;
    }
}
