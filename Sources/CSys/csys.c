#include "csys.h"

#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/mount.h>
#include <net/if.h>
#include <net/route.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/processor_info.h>
#include <mach/mach_host.h>
#include <mach/vm_page_size.h>
#include <libproc.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOBlockStorageDriver.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <sys/resource.h>

static mach_port_t host_port(void) {
    static mach_port_t host = MACH_PORT_NULL;
    if (host == MACH_PORT_NULL) host = mach_host_self();
    return host;
}

// MARK: - Rede

int csys_net_read(csys_iface *out, int max) {
    int mib[6] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0;
    if (sysctl(mib, 6, NULL, &len, NULL, 0) < 0 || len == 0) return 0;
    char *buf = malloc(len);
    if (!buf) return 0;
    if (sysctl(mib, 6, buf, &len, NULL, 0) < 0) { free(buf); return 0; }
    int n = 0;
    char *lim = buf + len;
    char *next = buf;
    while (next + sizeof(struct if_msghdr) <= lim && n < max) {
        struct if_msghdr *ifm = (struct if_msghdr *)next;
        if (ifm->ifm_msglen == 0) break;
        if (ifm->ifm_type == RTM_IFINFO2 && next + sizeof(struct if_msghdr2) <= lim) {
            struct if_msghdr2 *if2 = (struct if_msghdr2 *)next;
            char name[IF_NAMESIZE + 1];
            memset(name, 0, sizeof name);
            if (if_indextoname(if2->ifm_index, name)) {
                csys_iface *o = &out[n++];
                memset(o, 0, sizeof *o);
                strlcpy(o->name, name, sizeof o->name);
                o->ibytes = if2->ifm_data.ifi_ibytes;
                o->obytes = if2->ifm_data.ifi_obytes;
                o->baudrate = if2->ifm_data.ifi_baudrate;
                o->up = (if2->ifm_flags & IFF_UP) != 0;
                o->loopback = (if2->ifm_flags & IFF_LOOPBACK) != 0;
            }
        }
        next += ifm->ifm_msglen;
    }
    free(buf);
    return n;
}

// MARK: - CPU

int csys_cpu_ticks(uint32_t *busy, uint32_t *total, int max) {
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t ninfo = 0;
    if (host_processor_info(host_port(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &ninfo) != KERN_SUCCESS || !info)
        return 0;
    processor_cpu_load_info_t loads = (processor_cpu_load_info_t)info;
    int n = (int)ncpu < max ? (int)ncpu : max;
    for (int i = 0; i < n; i++) {
        uint32_t u = loads[i].cpu_ticks[CPU_STATE_USER];
        uint32_t s = loads[i].cpu_ticks[CPU_STATE_SYSTEM];
        uint32_t ni = loads[i].cpu_ticks[CPU_STATE_NICE];
        uint32_t id = loads[i].cpu_ticks[CPU_STATE_IDLE];
        busy[i] = u + s + ni;
        total[i] = u + s + ni + id;
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, (vm_size_t)ninfo * sizeof(integer_t));
    return n;
}

static int data_u32(CFTypeRef p, uint32_t *out) {
    if (!p || CFGetTypeID(p) != CFDataGetTypeID() || CFDataGetLength((CFDataRef)p) < 4) return 0;
    CFDataGetBytes((CFDataRef)p, CFRangeMake(0, 4), (UInt8 *)out);
    return 1;
}

int csys_core_types(char *types, int max) {
    for (int i = 0; i < max; i++) types[i] = 0;
    io_registry_entry_t cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus");
    if (!cpus) return 0;
    int found = 0;
    io_iterator_t it = 0;
    if (IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &it) == KERN_SUCCESS) {
        io_registry_entry_t e;
        while ((e = IOIteratorNext(it))) {
            int idx = -1;
            uint32_t v = 0;
            CFTypeRef idp = IORegistryEntryCreateCFProperty(e, CFSTR("logical-cpu-id"), kCFAllocatorDefault, 0);
            if (data_u32(idp, &v)) idx = (int)v;
            if (idp) CFRelease(idp);
            if (idx < 0) {
                io_name_t nm;
                if (IORegistryEntryGetName(e, nm) == KERN_SUCCESS && strncmp(nm, "cpu", 3) == 0) idx = atoi(nm + 3);
            }
            CFTypeRef t = IORegistryEntryCreateCFProperty(e, CFSTR("cluster-type"), kCFAllocatorDefault, 0);
            if (t && CFGetTypeID(t) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)t) >= 1 && idx >= 0 && idx < max) {
                UInt8 c = 0;
                CFDataGetBytes((CFDataRef)t, CFRangeMake(0, 1), &c);
                if (c == 'E' || c == 'P') { types[idx] = (char)c; found++; }
            }
            if (t) CFRelease(t);
            IOObjectRelease(e);
        }
        IOObjectRelease(it);
    }
    IOObjectRelease(cpus);
    return found;
}

// MARK: - Processos

int csys_child_pids(int ppid, int *out, int max) {
    if (max <= 0) return 0;
    memset(out, 0, sizeof(int) * (size_t)max);
    // o valor de retorno muda entre versões (bytes ou quantidade): conta os PIDs preenchidos
    if (proc_listchildpids(ppid, out, max * (int)sizeof(int)) < 0) return 0;
    int n = 0;
    for (int i = 0; i < max; i++) if (out[i] > 0) out[n++] = out[i];
    return n;
}

int csys_proc_usage(int pid, uint64_t *cpu_raw, uint64_t *footprint, char *name, int namelen) {
    struct rusage_info_v2 ri;
    memset(&ri, 0, sizeof ri);
    if (proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&ri) != 0) return -1;
    if (cpu_raw) *cpu_raw = ri.ri_user_time + ri.ri_system_time;
    if (footprint) *footprint = ri.ri_phys_footprint;
    if (name && namelen > 0) {
        name[0] = 0;
        proc_name(pid, name, (uint32_t)namelen);
    }
    return 0;
}

double csys_abs_to_ns(void) {
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.denom == 0) return 1.0;
    return (double)tb.numer / (double)tb.denom;
}

// MARK: - GPU

double csys_gpu_utilization(void) {
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) != KERN_SUCCESS)
        return -1;
    double best = -1;
    io_registry_entry_t e;
    while ((e = IOIteratorNext(it))) {
        CFTypeRef p = IORegistryEntryCreateCFProperty(e, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
        if (p && CFGetTypeID(p) == CFDictionaryGetTypeID()) {
            CFTypeRef u = CFDictionaryGetValue((CFDictionaryRef)p, CFSTR("Device Utilization %"));
            if (u && CFGetTypeID(u) == CFNumberGetTypeID()) {
                double v = 0;
                CFNumberGetValue((CFNumberRef)u, kCFNumberDoubleType, &v);
                if (v > best) best = v;
            }
        }
        if (p) CFRelease(p);
        IOObjectRelease(e);
    }
    IOObjectRelease(it);
    return best;
}

// MARK: - Disco

static uint64_t dict_u64(CFDictionaryRef d, const char *key) {
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!k) return 0;
    CFTypeRef v = CFDictionaryGetValue(d, k);
    CFRelease(k);
    uint64_t out = 0;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &out);
    return out;
}

int csys_disk_io(const char *path,
                 uint64_t *bytes_read, uint64_t *bytes_written,
                 uint64_t *ops_read, uint64_t *ops_written,
                 uint64_t *time_read_ns, uint64_t *time_written_ns,
                 char *bsd, int bsdlen) {
    struct statfs st;
    if (statfs(path, &st) != 0) return -1;
    const char *dev = st.f_mntfromname;
    if (strncmp(dev, "/dev/", 5) != 0) return -1;      // rede (SMB/NFS) ou sistema virtual
    dev += 5;
    if (bsd && bsdlen > 0) strlcpy(bsd, dev, (size_t)bsdlen);
    CFMutableDictionaryRef match = IOBSDNameMatching(kIOMainPortDefault, 0, dev);
    if (!match) return -1;
    io_registry_entry_t e = IOServiceGetMatchingService(kIOMainPortDefault, match);   // consome `match`
    int ok = -1;
    // sobe pela árvore (volume → contêiner APFS → partição → disco) até o driver do disco físico
    for (int depth = 0; e && depth < 24; depth++) {
        if (IOObjectConformsTo(e, "IOBlockStorageDriver")) {
            CFTypeRef stats = IORegistryEntryCreateCFProperty(e, CFSTR(kIOBlockStorageDriverStatisticsKey),
                                                              kCFAllocatorDefault, 0);
            if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
                CFDictionaryRef d = (CFDictionaryRef)stats;
                if (bytes_read) *bytes_read = dict_u64(d, kIOBlockStorageDriverStatisticsBytesReadKey);
                if (bytes_written) *bytes_written = dict_u64(d, kIOBlockStorageDriverStatisticsBytesWrittenKey);
                if (ops_read) *ops_read = dict_u64(d, kIOBlockStorageDriverStatisticsReadsKey);
                if (ops_written) *ops_written = dict_u64(d, kIOBlockStorageDriverStatisticsWritesKey);
                if (time_read_ns) *time_read_ns = dict_u64(d, kIOBlockStorageDriverStatisticsTotalReadTimeKey);
                if (time_written_ns) *time_written_ns = dict_u64(d, kIOBlockStorageDriverStatisticsTotalWriteTimeKey);
                ok = 0;
            }
            if (stats) CFRelease(stats);
            IOObjectRelease(e);
            e = 0;
            break;
        }
        io_registry_entry_t parent = 0;
        kern_return_t kr = IORegistryEntryGetParentEntry(e, kIOServicePlane, &parent);
        IOObjectRelease(e);
        e = (kr == KERN_SUCCESS) ? parent : 0;
    }
    if (e) IOObjectRelease(e);
    return ok;
}

// MARK: - Memória

int csys_memory(uint64_t *app, uint64_t *wired, uint64_t *compressed, uint64_t *total, int *pressure) {
    vm_statistics64_data_t vs;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host_port(), HOST_VM_INFO64, (host_info64_t)&vs, &cnt) != KERN_SUCCESS) return -1;
    uint64_t page = (uint64_t)vm_kernel_page_size;
    uint64_t internal = vs.internal_page_count, purgeable = vs.purgeable_count;
    if (app) *app = (internal > purgeable ? internal - purgeable : 0) * page;
    if (wired) *wired = (uint64_t)vs.wire_count * page;
    if (compressed) *compressed = (uint64_t)vs.compressor_page_count * page;
    if (total) {
        uint64_t mem = 0;
        size_t sz = sizeof mem;
        if (sysctlbyname("hw.memsize", &mem, &sz, NULL, 0) != 0) mem = 0;
        *total = mem;
    }
    if (pressure) {
        int lvl = 1;
        size_t sz = sizeof lvl;
        if (sysctlbyname("kern.memorystatus_vm_pressure_level", &lvl, &sz, NULL, 0) != 0) lvl = 1;
        *pressure = lvl;
    }
    return 0;
}

// MARK: - Convivência com outros apps

int csys_set_disk_yield(int enable) {
    return setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, enable ? IOPOL_STANDARD : IOPOL_DEFAULT);
}

int csys_on_battery(void) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return -1;
    CFStringRef type = IOPSGetProvidingPowerSourceType(info);
    int r = -1;
    if (type) r = CFStringCompare(type, CFSTR(kIOPMBatteryPowerKey), 0) == kCFCompareEqualTo ? 1 : 0;
    CFRelease(info);
    return r;
}
