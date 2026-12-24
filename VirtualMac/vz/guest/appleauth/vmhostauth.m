/*
 * vmhostauth.m - Root helper that enables/disables the Virtual Mac Apple ID,
 * iCloud, APNs, and IDS compatibility injections inside the macOS guest.
 *
 * Mirrors UniXNU's owner-compat-inject allowlist on stock Apple macOS kernels
 * when guest SIP enforcement is relaxed (csr_config = 0x6f via vmmhook /
 * VZGuestRuntimePolicy + -arm64e_preview_abi + amfi_get_out_of_my_way=0x1):
 *   - Copies allowlisted /System/Library/Launch{Daemons,Agents} plists into
 *     /Library/VirtualMac/AppleAuth/overrides/{system,gui}/
 *   - Adds EnvironmentVariables.DYLD_INSERT_LIBRARIES pointing to
 *     libvirtualmac_apple_auth.dylib (and libvirtualmac_ids_compat.dylib for
 *     identityservicesd)
 *   - Runs launchctl bootout + launchctl bootstrap for each job.
 *
 * Usage:
 *   vmhostauth status      JSON status of SIP, anisetted, and injected jobs
 *   vmhostauth enable      Inject system daemons + active console user agents
 *   vmhostauth boot-apply  Apply system daemons now, then wait for console user
 *   vmhostauth disable     Restore stock system LaunchDaemons / LaunchAgents
 */

#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#define VMA_BASE_DIR       "/Library/VirtualMac/AppleAuth"
#define VMA_OVERRIDE_DIR   "/Library/VirtualMac/AppleAuth/overrides"
#define VMA_AUTH_DYLIB     "/Library/VirtualMac/AppleAuth/libvirtualmac_apple_auth.dylib"
#define VMA_IDS_DYLIB      "/Library/VirtualMac/AppleAuth/libvirtualmac_ids_compat.dylib"
#define VMA_DISABLE_PATH   "/private/var/db/virtualmac-auth/disable_auth_compat"
#define VMA_STATE_DIR      "/private/var/db/virtualmac-auth"
#define VMA_LAUNCHCTL      "/bin/launchctl"

#define VMA_CSR_ALLOW_UNRESTRICTED_FS 0x2u
#define VMA_CSR_ALLOW_TASK_FOR_PID    0x4u

typedef struct {
    const char *label;
    const char *system_plist;
    bool is_daemon;
    bool include_ids_dylib;
} VMAJobSpec;

static const VMAJobSpec kJobs[] = {
    /* System LaunchDaemons */
    { "com.apple.akd",
      "/System/Library/LaunchDaemons/com.apple.akd.plist", true, false },
    { "com.apple.apsd",
      "/System/Library/LaunchDaemons/com.apple.apsd.plist", true, false },
    { "com.apple.cloudd",
      "/System/Library/LaunchDaemons/com.apple.cloudd.plist", true, false },
    { "com.apple.appstored",
      "/System/Library/LaunchDaemons/com.apple.appstored.plist", true, false },

    /* Per-user GUI LaunchAgents */
    { "com.apple.akd",
      "/System/Library/LaunchAgents/com.apple.akd.plist", false, false },
    { "com.apple.accountsd",
      "/System/Library/LaunchAgents/com.apple.accountsd.plist", false, false },
    { "com.apple.appleaccountd",
      "/System/Library/LaunchAgents/com.apple.appleaccountd.plist", false, false },
    { "com.apple.cdpd",
      "/System/Library/LaunchAgents/com.apple.cdpd.plist", false, false },
    { "com.apple.cloudd",
      "/System/Library/LaunchAgents/com.apple.cloudd.plist", false, false },
    { "com.apple.identityservicesd",
      "/System/Library/LaunchAgents/com.apple.identityservicesd.plist", false, true },
    { "com.apple.bird",
      "/System/Library/LaunchAgents/com.apple.bird.plist", false, false },
    { "com.apple.cloudphotod",
      "/System/Library/LaunchAgents/com.apple.cloudphotod.plist", false, false },
    { "com.apple.familycircled",
      "/System/Library/LaunchAgents/com.apple.familycircled.plist", false, false },
    { "com.apple.amsaccountsd",
      "/System/Library/LaunchAgents/com.apple.amsaccountsd.plist", false, false },
    { "com.apple.protectedcloudstorage.protectedcloudkeysyncing",
      "/System/Library/LaunchAgents/com.apple.protectedcloudstorage.protectedcloudkeysyncing.plist",
      false, false },
    { "com.apple.systemprofiler",
      "/System/Library/LaunchAgents/com.apple.systemprofiler.plist",
      false, false },
};

static bool
vma_is_virtual_mac(void)
{
    const char *force = getenv("VIRTUALMAC_APPLE_AUTH_FORCE");
    if (force && strcmp(force, "1") == 0)
        return true;
    char model[64] = "";
    size_t len = sizeof(model) - 1;
    if (sysctlbyname("hw.model", model, &len, NULL, 0) != 0)
        return false;
    model[len] = '\0';
    return strncmp(model, "VirtualMac", 10) == 0;
}

static int
vma_sip_state(void)
{
    void *handle = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    if (!handle) return -1;
    union { void *p; int (*fn)(uint32_t); } u;
    u.p = dlsym(handle, "csr_check");
    if (!u.fn) {
        dlclose(handle);
        return -1;
    }
    int fs_ok = (u.fn(VMA_CSR_ALLOW_UNRESTRICTED_FS) == 0);
    int tfp_ok = (u.fn(VMA_CSR_ALLOW_TASK_FOR_PID) == 0);
    dlclose(handle);
    return (fs_ok && tfp_ok) ? 0 : 1;
}

static uid_t
vma_console_uid(void)
{
    const char *env_uid = getenv("VMHOSTAUTH_UID");
    if (env_uid && env_uid[0]) {
        long v = strtol(env_uid, NULL, 10);
        if (v >= 500) return (uid_t)v;
    }
    struct stat st;
    /* Ignore root (0) and system accounts such as _windowserver (88) that
     * transiently own /dev/console before the Aqua user session (uid >= 500) logs in. */
    if (stat("/dev/console", &st) == 0 && st.st_uid >= 500)
        return st.st_uid;
    return 0;
}

static bool
vma_probe_anisetted_health(void)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return false;
    struct timeval tv = { .tv_sec = 1, .tv_usec = 500000 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(6969);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return false;
    }
    const char *req = "GET /health HTTP/1.1\r\nHost: 127.0.0.1:6969\r\nConnection: close\r\n\r\n";
    (void)send(fd, req, strlen(req), 0);
    char buf[512];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    close(fd);
    if (n <= 0) return false;
    buf[n] = '\0';
    return strstr(buf, "200") != NULL;
}

static int
vma_run(NSArray<NSString *> *args, NSString **outputOut)
{
    NSPipe *pipe = [NSPipe pipe];
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@VMA_LAUNCHCTL];
    task.arguments = args;
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        if (outputOut) *outputOut = err.localizedDescription ?: @"launch failed";
        return -1;
    }
    [task waitUntilExit];
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    if (outputOut) {
        *outputOut = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    }
    return task.terminationStatus;
}

static NSString *
vma_override_path(const VMAJobSpec *job)
{
    return [NSString stringWithFormat:@"%s/%s/%s.plist",
            VMA_OVERRIDE_DIR, job->is_daemon ? "system" : "gui", job->label];
}

static NSString *
vma_dylib_string_for_job(const VMAJobSpec *job)
{
    if (job->include_ids_dylib &&
        [[NSFileManager defaultManager] fileExistsAtPath:@VMA_IDS_DYLIB]) {
        return [NSString stringWithFormat:@"%s:%s", VMA_AUTH_DYLIB, VMA_IDS_DYLIB];
    }
    return @VMA_AUTH_DYLIB;
}

static bool
vma_job_is_injected(const VMAJobSpec *job, uid_t uid)
{
    NSString *target = job->is_daemon
        ? [NSString stringWithFormat:@"system/%s", job->label]
        : [NSString stringWithFormat:@"gui/%u/%s", (unsigned)uid, job->label];
    NSString *out = nil;
    int rc = vma_run(@[@"print", target], &out);
    if (rc != 0 || !out.length) return false;
    /* Check the job's own loaded plist path rather than any DYLD_INSERT_LIBRARIES
     * substring: Aqua's `inherited environment` contains libvirtualmac_apple_auth.dylib
     * even when a GUI LaunchAgent is still running its stock /System plist. */
    NSString *wantPath = [NSString stringWithFormat:@"path = %@", vma_override_path(job)];
    return [out containsString:wantPath];
}

static void
vma_wait_bootout(NSString *target)
{
    for (int i = 0; i < 60; i++) {
        NSString *probe = nil;
        if (vma_run(@[@"print", target], &probe) != 0) {
            break;
        }
        usleep(50 * 1000);
    }
    usleep(50 * 1000);
}

static bool
vma_write_override_plist(const VMAJobSpec *job)
{
    NSString *srcPath = [NSString stringWithUTF8String:job->system_plist];
    NSData *raw = [NSData dataWithContentsOfFile:srcPath];
    if (!raw.length) return false;
    NSError *err = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:raw
                                                       options:NSPropertyListMutableContainersAndLeaves
                                                        format:NULL
                                                         error:&err];
    if (![obj isKindOfClass:[NSMutableDictionary class]]) return false;
    NSMutableDictionary *plist = (NSMutableDictionary *)obj;

    NSMutableDictionary *env = [plist[@"EnvironmentVariables"] isKindOfClass:[NSDictionary class]]
        ? [plist[@"EnvironmentVariables"] mutableCopy]
        : [NSMutableDictionary dictionary];
    NSString *want = vma_dylib_string_for_job(job);
    NSString *existing = env[@"DYLD_INSERT_LIBRARIES"];
    if ([existing isKindOfClass:[NSString class]] && existing.length > 0) {
        if (![existing containsString:@VMA_AUTH_DYLIB]) {
            env[@"DYLD_INSERT_LIBRARIES"] = [NSString stringWithFormat:@"%@:%@", existing, want];
        }
    } else {
        env[@"DYLD_INSERT_LIBRARIES"] = want;
    }
    plist[@"EnvironmentVariables"] = env;

    NSData *outData = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                 format:NSPropertyListXMLFormat_v1_0
                                                                options:0
                                                                  error:&err];
    if (!outData.length) return false;

    NSString *dstPath = vma_override_path(job);
    NSString *dstDir = [dstPath stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil];
    if (![outData writeToFile:dstPath atomically:YES]) return false;
    chmod(dstPath.fileSystemRepresentation, 0644);
    chown(dstPath.fileSystemRepresentation, 0, 0);
    return true;
}

static bool
vma_enable_job(const VMAJobSpec *job, uid_t uid)
{
    if (![[NSFileManager defaultManager] fileExistsAtPath:[NSString stringWithUTF8String:job->system_plist]])
        return false;
    if (vma_job_is_injected(job, uid))
        return true;
    if (!vma_write_override_plist(job))
        return false;

    NSString *domain = job->is_daemon
        ? @"system"
        : [NSString stringWithFormat:@"gui/%u", (unsigned)uid];
    NSString *target = [NSString stringWithFormat:@"%@/%s", domain, job->label];
    NSString *overridePlist = vma_override_path(job);

    NSString *out = nil;
    (void)vma_run(@[@"bootout", target], &out);
    vma_wait_bootout(target);
    int rc = -1;
    for (int attempt = 0; attempt < 4; attempt++) {
        rc = vma_run(@[@"bootstrap", domain, overridePlist], &out);
        if (rc != 0 && !job->is_daemon) {
            rc = vma_run(@[@"asuser", [NSString stringWithFormat:@"%u", (unsigned)uid],
                           @VMA_LAUNCHCTL, @"bootstrap", domain, overridePlist], &out);
        }
        if (rc == 0) break;
        usleep(350 * 1000);
    }
    if (rc != 0) {
        fprintf(stderr, "[vmhostauth] bootstrap %s failed (rc=%d): %s\n",
                target.UTF8String, rc, out.UTF8String ?: "");
        return false;
    }
    (void)vma_run(@[@"kickstart", @"-k", target], &out);
    return true;
}

static void
vma_disable_job(const VMAJobSpec *job, uid_t uid)
{
    NSString *sysPath = [NSString stringWithUTF8String:job->system_plist];
    if (![[NSFileManager defaultManager] fileExistsAtPath:sysPath])
        return;
    NSString *domain = job->is_daemon
        ? @"system"
        : [NSString stringWithFormat:@"gui/%u", (unsigned)uid];
    NSString *target = [NSString stringWithFormat:@"%@/%s", domain, job->label];
    NSString *out = nil;
    (void)vma_run(@[@"bootout", target], &out);
    vma_wait_bootout(target);
    for (int attempt = 0; attempt < 3; attempt++) {
        int rc = vma_run(@[@"bootstrap", domain, sysPath], &out);
        if (rc != 0 && !job->is_daemon) {
            rc = vma_run(@[@"asuser", [NSString stringWithFormat:@"%u", (unsigned)uid],
                           @VMA_LAUNCHCTL, @"bootstrap", domain, sysPath], &out);
        }
        if (rc == 0) break;
        usleep(350 * 1000);
    }
}

static void
vma_ensure_state_dir(void)
{
    mkdir(VMA_STATE_DIR, 0755);
    chown(VMA_STATE_DIR, 0, 0);
    chmod(VMA_STATE_DIR, 0755);
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:@VMA_OVERRIDE_DIR "/system"
        withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:@VMA_OVERRIDE_DIR "/gui"
        withIntermediateDirectories:YES attributes:nil error:nil];
}

static int
vma_print_json(NSDictionary *dict)
{
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!data) return 1;
    fwrite(data.bytes, 1, data.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
    return 0;
}

static int
vma_cmd_status(void)
{
    int sip = vma_sip_state();
    uid_t uid = vma_console_uid();
    NSMutableArray *sysInjected = [NSMutableArray array];
    NSMutableArray *guiInjected = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kJobs) / sizeof(kJobs[0]); i++) {
        if (kJobs[i].is_daemon) {
            if (vma_job_is_injected(&kJobs[i], 0))
                [sysInjected addObject:[NSString stringWithUTF8String:kJobs[i].label]];
        } else if (uid > 0) {
            if (vma_job_is_injected(&kJobs[i], uid))
                [guiInjected addObject:[NSString stringWithUTF8String:kJobs[i].label]];
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    return vma_print_json(@{
        @"virtual_mac": @(vma_is_virtual_mac()),
        @"sip": sip == 0 ? @"disabled" : (sip > 0 ? @"protected" : @"unknown"),
        @"disabled_sentinel": @([fm fileExistsAtPath:@VMA_DISABLE_PATH]),
        @"dylib_present": @([fm fileExistsAtPath:@VMA_AUTH_DYLIB]),
        @"ids_dylib_present": @([fm fileExistsAtPath:@VMA_IDS_DYLIB]),
        @"anisetted_healthy": @(vma_probe_anisetted_health()),
        @"console_uid": @((unsigned)uid),
        @"injected_system": sysInjected,
        @"injected_gui": guiInjected,
    });
}

static int
vma_cmd_enable(bool waitForConsole)
{
    if (!vma_is_virtual_mac()) {
        return vma_print_json(@{ @"error": @"not_virtual_mac" });
    }
    if (geteuid() != 0) {
        return vma_print_json(@{ @"error": @"not_root" });
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:@VMA_DISABLE_PATH]) {
        return vma_print_json(@{ @"skipped": @"disabled_by_sentinel" });
    }
    if (![fm fileExistsAtPath:@VMA_AUTH_DYLIB]) {
        return vma_print_json(@{ @"error": @"dylib_missing" });
    }
    if (vma_sip_state() != 0) {
        return vma_print_json(@{ @"error": @"sip_enabled" });
    }

    vma_ensure_state_dir();

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_t grp = dispatch_group_create();
    NSMutableArray *enabledSys = [NSMutableArray array];
    NSMutableArray *enabledGui = [NSMutableArray array];
    __block uid_t finalUid = 0;

    /* Run system daemon injections in parallel so a slow bootout on one daemon
     * (e.g. apsd/appstored during early boot) NEVER blocks gui/<uid>/com.apple.akd. */
    for (size_t i = 0; i < sizeof(kJobs) / sizeof(kJobs[0]); i++) {
        if (!kJobs[i].is_daemon) continue;
        const VMAJobSpec *job = &kJobs[i];
        dispatch_group_async(grp, q, ^{
            if (vma_enable_job(job, 0)) {
                @synchronized (enabledSys) {
                    [enabledSys addObject:[NSString stringWithUTF8String:job->label]];
                }
            }
        });
    }

    /* Dedicated GUI watcher: polls /dev/console every 100ms and injects
     * gui/<uid>/com.apple.akd + gui/<uid>/com.apple.appleaccountd + remaining
     * agents in parallel the instant the desktop session appears. */
    dispatch_group_async(grp, q, ^{
        uid_t uid = vma_console_uid();
        if (waitForConsole && uid == 0) {
            for (int attempt = 0; attempt < 900 && uid == 0; attempt++) {
                usleep(100 * 1000);
                uid = vma_console_uid();
            }
        }
        finalUid = uid;
        if (uid == 0) return;

        if (waitForConsole) {
            NSString *akdTarget = [NSString stringWithFormat:@"gui/%u/com.apple.akd", (unsigned)uid];
            for (int attempt = 0; attempt < 60; attempt++) {
                NSString *probe = nil;
                if (vma_run(@[@"print", akdTarget], &probe) == 0) break;
                usleep(100 * 1000);
            }
        }

        dispatch_group_t guiGrp = dispatch_group_create();
        for (size_t i = 0; i < sizeof(kJobs) / sizeof(kJobs[0]); i++) {
            if (kJobs[i].is_daemon) continue;
            const VMAJobSpec *job = &kJobs[i];
            dispatch_group_async(guiGrp, q, ^{
                if (vma_enable_job(job, uid)) {
                    @synchronized (enabledGui) {
                        [enabledGui addObject:[NSString stringWithUTF8String:job->label]];
                    }
                }
            });
        }
        dispatch_group_wait(guiGrp, DISPATCH_TIME_FOREVER);
    });

    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);

    return vma_print_json(@{
        @"enabled": @YES,
        @"console_uid": @((unsigned)finalUid),
        @"injected_system": enabledSys,
        @"injected_gui": enabledGui,
    });
}

static int
vma_cmd_disable(void)
{
    if (geteuid() != 0) {
        return vma_print_json(@{ @"error": @"not_root" });
    }
    uid_t uid = vma_console_uid();
    for (size_t i = 0; i < sizeof(kJobs) / sizeof(kJobs[0]); i++) {
        if (kJobs[i].is_daemon) {
            vma_disable_job(&kJobs[i], 0);
        } else if (uid > 0) {
            vma_disable_job(&kJobs[i], uid);
        }
    }
    [[NSFileManager defaultManager] removeItemAtPath:@VMA_OVERRIDE_DIR error:nil];
    return vma_print_json(@{ @"enabled": @NO });
}

int
main(int argc, const char *argv[])
{
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "Usage: vmhostauth <status|enable|boot-apply|disable>\n");
            return 2;
        }
        const char *cmd = argv[1];
        if (strcmp(cmd, "status") == 0)
            return vma_cmd_status();
        if (strcmp(cmd, "enable") == 0)
            return vma_cmd_enable(false);
        if (strcmp(cmd, "boot-apply") == 0)
            return vma_cmd_enable(true);
        if (strcmp(cmd, "disable") == 0)
            return vma_cmd_disable();
        fprintf(stderr, "Unknown command: %s\n", cmd);
        return 2;
    }
}
