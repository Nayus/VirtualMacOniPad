# VirtualMacOniPad — Apple ID / iCloud / APNs / IDS Local Debug Handoff

> Exported for continuing live debugging on a local MacBook with direct LAN access to the iPad.

---

## 1. Repository & Build State

- **GitHub Repository**: `https://github.com/Nayus/VirtualMacOniPad`
- **Branch / Commit**: `main` (commit `b6294cf` + this handoff doc)
- **Pre-release (.deb ready to install)**:
  - Tag: `v2.2.0beta2-merged-1019`
  - URL: `https://github.com/Nayus/VirtualMacOniPad/releases/tag/v2.2.0beta2-merged-1019`
  - Asset: `VirtualMac2_2.2.0beta2-merged_1019_standalone.deb` (`com.mac.virtual.v2`, build `1019`)
  - SHA-256: `c70a0cc46638bd81ed941f7de65e30e1ce5349ad54dc4d14ca2f60efd906cff9`
- **Reference Upstream (UniXNU)**:
  - `https://github.com/UniXNU/UniXNU` (`scripts/apple-auth-compat/`, `scripts/ids-compat/`, `profiles/os/macos-27.3-26C5035r/patches/xnu-12377/owner-compat-inject.patch`)
  - `https://github.com/UniXNU/AppleAuthStore` (`scripts/macos_apns_mint.m`, `scripts/mint_macos_apns_identity.sh`)

### Target Device & VM Environment
- **iPad**: `iPad14,3` (M2 iPad Pro 11"), iPadOS 16.1.1, Dopamine rootless
- **SSH**: `mobile@<iPad-IP>` (e.g. `192.168.1.14`, root login disabled; use `sudo`)
- **PATH on iPad**: `export PATH=/var/jb/usr/bin:/var/jb/usr/sbin:/var/jb/bin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin`
- **Guest VM**: `/var/mobile/Media/VirtualMac/Golden Gate.bundle` (macOS 27.3.1, `NativeTouch` + `MacTrackpad`)
- **Installed optional tweaks on iPad (keep intact)**: `VZLowPower.dylib`, `com.mac.vzmemguard.plist`, `ldid`, `gawk`

### Preserved Fixes in `main` (Do Not Regress)
1. **SpringBoard black screen fix** (`VirtualMac/vz/tweak/VZKeyboardPassthrough.m`): uses `VZOverrideMethodOnClass` (`class_addMethod` first) + `isKindOfClass:` guards on `SBDockView` so inherited `-[UIView setHidden:]`/`setAlpha:` are never mutated globally.
2. **Slide Over + fullscreen top-dots** (`build-virtualmac2-standalone-deb.py`, `VZKeyboardPassthrough.m`): `UIRequiresFullScreen` omitted; only fullscreen top-center three-dots are hidden; gestures pass through when Slide Over (`floatingConfiguration` 1/2) is visible.
3. **Persistent Home Indicator hiding** (`VZKeyboardPassthrough.m`): hides `SBHomeGrabberView` via `[layer setOpacity:0.0f]` (**never** call `-[SBHomeGrabberView setHidden:]`, which triggers `NSAssert` Safe Mode crash!) and forces `SBBarSwipeAffordanceController _setKeyboardHomeAffordanceVisible:` to `NO`.
4. **Home Screen Display Name**: stripped version suffix (`虚拟Mac` / `Virtual Mac`).
5. **Magic Keyboard floating virtual keyboard fix** (`VirtualMac/vz/host/VirtualMacApp.m`): routes hardware key presses to non-`UIKeyInput` `VZViewController` (`canBecomeFirstResponder`) and calls `dismissSoftwareKeyboard` (`resignFirstResponder` + `endEditing:YES`) on `GCKeyboardDidConnectNotification`.
6. **5-finger tap virtual keyboard toggle** (`VirtualMac/vz/host/VirtualMacApp.m`): UIKit `UITapGestureRecognizer` (`numberOfTouchesRequired = 5`, `cancelsTouchesInView = YES`, `delaysTouchesEnded = YES`, 0.12s toggle delay, 0.40s debounce). `VZTouchScreenRelay.m` is intentionally untouched upstream.

---

## 2. Apple ID / iCloud / APNs / IDS Architecture Implemented in `b6294cf`

Because `VirtualMacOniPad` boots Apple's stock prebuilt macOS kernelcache (rather than building XNU from source like UniXNU), it replaces UniXNU's XNU `owner-compat-inject.patch` using the existing hypervisor runtime policy (`vmmhook.m` sets guest kernel `csr_config = 0x6f` on early boot) + virtual NVRAM `boot-args` (`-arm64e_preview_abi amfi_get_out_of_my_way=0x1`) + launchd plist overrides (`vmhostauth`) + Aqua `DYLD_INSERT_LIBRARIES`.

### Added / Modified Files
| File | Purpose |
| --- | --- |
| `VirtualMac/vz/guest/appleauth/anisetted/vmhostanisetted.mm` | Clean-room loopback Anisette-v3 daemon (`127.0.0.1:6969`), built against pinned MIT `apple-auth v0.1.3` + `MbedTLS 3.6.2`. Lazily provisions ADI state to `/private/var/db/virtualmac-auth/adi` (`0600`) and serves `X-Apple-I-MD*`, `X-UniXNU-GSA-Client-Info`, `X-UniXNU-GSA-Device-Id`. **Already verified live against Apple GSA on macOS 27.2.1.** |
| `VirtualMac/vz/guest/appleauth/VirtualMacAppleAuthCompat.m` | 3-slice universal (`x86_64` + `arm64` + `arm64e`) compat dylib installed at `/Library/VirtualMac/AppleAuth/libvirtualmac_apple_auth.dylib`. Self-gates on `hw.model == VirtualMac*` and `getprogname()` allowlist BEFORE any filesystem syscall. Modules: (1) `DYLD_INTERPOSE` Keychain `SecItemAdd`/`SecItemUpdate` (`SecAccessControl`/`akpu` → `cku`), (2) AuthKit/Anisette loopback relay + `AKDevice -isVirtualMachine -> NO` + `isStrongDeviceIdentitySupported -> NO` + `_isProcessExemptedFromVMBAA -> YES` + `AIASSession` GSA 4-tuple & `Request.cpd` alignment + AppleAccount Absinthe skip, (3) `cdpd` non-SEP interactive guard, (4) `cloudd` Persona/C2/HTTP3 guard, (5) `apsd` BAA opt-out (`baaPushIdentityEnabled=NO`, `deviceIdentitySupported=NO`, `albertIdentitySupported=YES`) + optional standalone P12 loader, (6) `System Settings` ExtensionKit `_EXHostConfiguration`/`_EXLaunchConfiguration` env propagation. |
| `VirtualMac/vz/guest/appleauth/VirtualMacIdsCompat.mm` | 3-slice universal (`x86_64` + `arm64` + `arm64e`) IDS compat dylib at `/Library/VirtualMac/AppleAuth/libvirtualmac_ids_compat.dylib`. Provides software P-256 (`SecKeyP256Private`), software Kyber1024 (`libcorecrypto`), `IDSBAASigner`/`wantsBAASigning -> NO`, and strips `x-apple-baa-*` error headers in `identityservicesd`. |
| `VirtualMac/vz/guest/appleauth/vmhostauth.m` | Root CLI (`/Library/VirtualMac/AppleAuth/vmhostauth`, symlinked at `/usr/local/bin/vmhostauth`) with `status`, `enable`, `boot-apply`, `disable`. Copies allowlisted `/System/Library/Launch{Daemons,Agents}` plists into `/Library/VirtualMac/AppleAuth/overrides/{system,gui}/`, injects `DYLD_INSERT_LIBRARIES`, and runs `launchctl bootout` + `launchctl bootstrap` + `kickstart -k`. |
| `VirtualMac/vz/guest/appleauth/com.mac.virtual.anisetted.plist` | System LaunchDaemon starting `vmhostanisetted --port 6969 --state-dir /private/var/db/virtualmac-auth/adi`. |
| `VirtualMac/vz/guest/appleauth/com.mac.virtual.appleauth.plist` | System LaunchDaemon running `vmhostauth boot-apply` on boot. |
| `VirtualMac/vz/guest/appleauth/build.py` | Fetches & SHA-256 verifies `apple-auth v0.1.3` + `mbedtls 3.6.2` into `.cache/apple-auth-deps/` and builds + ad-hoc signs all 4 binaries. |
| `VirtualMac/scripts/build-guest-tools.sh` | Calls `appleauth/build.py` and packages `/Library/VirtualMac/AppleAuth/*` and LaunchDaemon plists into `VirtualMacGuestTools.tar.gz`. |
| `VirtualMac/vz/host/VZGuestTools.m` | Stages `amfi_get_out_of_my_way=0x1` alongside `-arm64e_preview_abi` in virtual NVRAM `boot-args` when OpenGL Acceleration is on; installs/bootstraps AppleAuth LaunchDaemons in `VZGuestToolsInstallPayload`; cleans up in `VZGuestToolsUninstall`. |
| `VirtualMac/vz/guest/VirtualMacGuestToolsApp.m` | Appends `/Library/VirtualMac/AppleAuth/libvirtualmac_apple_auth.dylib` to Aqua `DYLD_INSERT_LIBRARIES` when guest SIP is relaxed. |

### Launchd Jobs Injected by `vmhostauth`
- **System LaunchDaemons (`system/`)**:
  - `com.apple.akd` (`flags=0x0`)
  - `com.apple.apsd` (`flags=0x0`)
  - `com.apple.cloudd` (`flags=0x0`)
  - `com.apple.appstored` (`flags=0x0`)
- **User LaunchAgents (`gui/<uid>/`)**:
  - `com.apple.akd` (`flags=0x0`)
  - `com.apple.accountsd` (**`flags=0x2000(library-validation)` — requires `amfi_get_out_of_my_way=0x1`**)
  - `com.apple.appleaccountd` (`flags=0x0`)
  - `com.apple.cdpd` (`flags=0x0`)
  - `com.apple.cloudd` (`flags=0x0`)
  - `com.apple.identityservicesd` (`flags=0x0`, injects BOTH `libvirtualmac_apple_auth.dylib` and `libvirtualmac_ids_compat.dylib`)
  - `com.apple.bird`, `com.apple.cloudphotod`, `com.apple.familycircled`, `com.apple.amsaccountsd`, `com.apple.protectedcloudstorage.protectedcloudkeysyncing`

---

## 3. Fast Local Iteration on Your MacBook

### First-Time Setup on MacBook
```bash
git clone https://github.com/Nayus/VirtualMacOniPad.git
cd VirtualMacOniPad
# Required only for full .deb build (not needed for guest-only rebuilds):
brew install ldid-procursus
```

### Option A: Fast Guest-Only Rebuild (~3 seconds after first build)
Use this while iterating on `VirtualMacAppleAuthCompat.m`, `VirtualMacIdsCompat.mm`, `vmhostauth.m`, or `vmhostanisetted.mm` — no need to rebuild or reinstall the iPad `.deb`!
```bash
python3 VirtualMac/vz/guest/appleauth/build.py --output /tmp/appleauth-out
```
Then copy `/tmp/appleauth-out/*` into the macOS guest (via Shared Folder, AirDrop/clipboard, or SSH into the macOS guest) and apply live:
```bash
# Inside macOS guest:
sudo cp -f /tmp/appleauth-out/* /Library/VirtualMac/AppleAuth/
sudo chown -R root:wheel /Library/VirtualMac/AppleAuth
sudo chmod 755 /Library/VirtualMac/AppleAuth/*
sudo xattr -cr /Library/VirtualMac/AppleAuth
sudo launchctl kickstart -k system/com.mac.virtual.anisetted
sudo vmhostauth disable && sudo vmhostauth enable
```

### Option B: Full iPad `.deb` Rebuild & Deploy
```bash
bash build-on-mac.sh --release-version 2.2.0beta2-merged --build-number 1020
scp output/VirtualMac2_2.2.0beta2-merged_1020_standalone.deb mobile@192.168.1.14:/tmp/
# IMPORTANT: Shut down macOS VM cleanly first before installing!
ssh mobile@192.168.1.14 'export PATH=/var/jb/usr/bin:/var/jb/usr/sbin:/var/jb/bin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin; sudo dpkg -i /tmp/VirtualMac2_2.2.0beta2-merged_1020_standalone.deb && sudo rm -f /tmp/VirtualMac2_2.2.0beta2-merged_1020_standalone.deb && sudo /var/jb/usr/bin/sbreload'
```

---

## 4. Step-by-Step Live Debug Playbook (Inside macOS Guest)

> **Important**: On the very first boot after upgrading to `build 1019`, `VZGuestTools` writes `amfi_get_out_of_my_way=0x1` into virtual NVRAM `boot-args` before starting the VM (verify with `nvram boot-args`). If `nvram boot-args` does not show `amfi_get_out_of_my_way=0x1`, shut down and boot the VM once more with **Virtual Mac Guest Tools + OpenGL Acceleration** enabled.

### Step 1: Verify Baseline Health
Run in macOS guest Terminal:
```bash
vmhostauth status
nvram boot-args
sysctl hw.model kern.hv_vmm_present
ioreg -rd1 -c IOPlatformExpertDevice | grep -E "IOPlatformSerialNumber|IOPlatformUUID|model"
launchctl getenv DYLD_INSERT_LIBRARIES
cat /tmp/virtualmac-anisetted.log
cat /tmp/virtualmac-appleauth.log
```
Expected healthy baseline:
- `sip`: `"disabled"`
- `anisetted_healthy`: `true`
- `injected_system`: `["com.apple.akd", "com.apple.apsd", "com.apple.cloudd", "com.apple.appstored"]`
- `injected_gui`: includes `com.apple.akd`, `com.apple.accountsd`, `com.apple.appleaccountd`, `com.apple.cdpd`, `com.apple.cloudd`, `com.apple.identityservicesd`, ...
- `nvram boot-args`: contains `-arm64e_preview_abi` and `amfi_get_out_of_my_way=0x1`

### Step 2: Test Loopback Anisette Provisioning Live Inside Guest
```bash
curl -s http://127.0.0.1:6969/health; echo
curl -s http://127.0.0.1:6969/ | python3 -m json.tool
```
Expected: HTTP 200 JSON containing `X-Apple-I-MD`, `X-Apple-I-MD-M`, `X-Apple-I-MD-RINFO`, `X-Apple-I-MD-LU`, `X-UniXNU-GSA-Client-Info`, `X-UniXNU-GSA-Device-Id`, and `/private/var/db/virtualmac-auth/adi/profile.bin` created.

### Step 3: Verify Dylibs Actually Loaded Into Target Daemons
```bash
for p in akd accountsd appleaccountd cdpd cloudd apsd identityservicesd "System Settings"; do
  pids=$(pgrep -x "$p" 2>/dev/null || true)
  for pid in $pids; do
    hit=$(sudo vmmap "$pid" 2>/dev/null | grep -o "libvirtualmac_[a-z_]*\.dylib" | sort -u | tr '\n' ' ')
    printf "%-20s pid=%-6s loaded=[%s]\n" "$p" "$pid" "$hit"
  done
done
```
If any daemon shows `loaded=[]`:
- Check `launchctl print gui/$(id -u)/com.apple.<name> | grep -A5 environment` (or `system/com.apple.<name>`).
- Check `log show --last 2m --predicate 'eventMessage CONTAINS "libvirtualmac" OR eventMessage CONTAINS "DYLD_INSERT" OR process == "amfid"'`.

### Step 4: Capture Live Sign-In Logs While Signing In to Apple Account
Open two Terminal windows or run in background while attempting sign-in in **System Settings → Sign in with your Apple Account**:
```bash
log stream --style compact --level debug --predicate \
  'process IN {"akd","accountsd","appleaccountd","cdpd","cloudd","apsd","identityservicesd","System Settings","AppleIDSettings"} OR subsystem == "com.apple.AuthKit" OR subsystem == "org.unixnu.ids-compat"' \
  | tee /tmp/appleid-debug.log
```
To turn on verbose stderr logging from `libvirtualmac_apple_auth.dylib`, temporarily add `UNIXNU_AUTH_VERBOSE=1` to `/Library/VirtualMac/AppleAuth/overrides/*/com.apple.akd.plist` (and set `StandardErrorPath = /tmp/akd-auth.log`) then `sudo launchctl kickstart -k gui/$(id -u)/com.apple.akd`.

---

## 5. Known Likely Failure Modes & Exact Fixes

1. **`launchctl bootout` / `bootstrap` fails with error 150 / 125 / 3 on system daemons**:
   - On macOS 27, some system plists in `/System/Library/LaunchDaemons` may have `Program` vs `ProgramArguments` or require `launchctl enable` / `launchctl kickstart -k` or removing `Disabled`. Check `/tmp/virtualmac-appleauth.log` for exact `rc=` and stderr from `vmhostauth`.
   - Note: `launchctl bootout system/com.apple.akd` may take >120ms to tear down Mach services; increase `usleep(120 * 1000)` in `vmhostauth.m` to `500 * 1000` (or retry `bootstrap` up to 3 times) if `bootstrap` reports "Service already exists / error 5".

2. **`akd` fails with `-7005` / `-7022` / `-7066` / `-7113` / "Could not connect to server" / "Verification Failed"**:
   - Check `/tmp/appleid-debug.log` for the exact `AKAuthenticationError` code and HTTP status from `gsa.apple.com` / `gsas.apple.com` / `idmsa.apple.com`.
   - Verify whether macOS 27.3.1 renamed or changed any selector in `akd` (`AKNativeAnisetteService`, `AKAnisetteProvisioningService`, `AIASSession`, `AKStrongDeviceIdentitySigner`, `AKDevice`) using `strings` / `nm` / Objective-C runtime introspection on `/System/Library/PrivateFrameworks/AuthKit.framework/Versions/A/Support/akd`.
   - Specifically check `AIASSession`: earlier on macOS 27.2.1 `strings akd` did NOT show `AIASSession` inside `akd` itself — check if `AIASSession` lives in `AppleIDAuthSupport.framework` (`dlopen("/System/Library/PrivateFrameworks/AppleIDAuthSupport.framework/AppleIDAuthSupport", ...)`) and verify its exact `requestWithURL:...` selector signature on macOS 27.3.1! If the selector changed on macOS 27, update `hook_aias_request_with_url` in `VirtualMacAppleAuthCompat.m`!

3. **`AppleIDSettings` / `InternetAccounts` ExtensionKit `.appex` doesn't get injected**:
   - Check `pgrep -fl "AppleID|Account|Settings"` while the sign-in sheet is open, then run `sudo vmmap <pid> | grep libvirtualmac_apple_auth`.
   - If not loaded, check the exact ExtensionKit process name (`ps -p <pid> -o comm=`) and verify it matches `g_is_icloud_auth_client` in `VirtualMacAppleAuthCompat.m`, and check whether `System Settings` spawns it via `ExtensionKit` (`_EXHostSessionDriver`) or `pkd`/`pluginkit`.

4. **`apsd` fails to obtain an APNs Push Certificate / Token**:
   - Inspect: `log show --last 5m --predicate 'process == "apsd"' | tail -n 80`
   - If `apsd` cannot mint an Albert certificate inside the VM, mint a real standalone PKCS#12 identity on your **physical MacBook** (SIP disabled, or from a working macOS) using UniXNU's `UniXNU/AppleAuthStore` tool `scripts/mint_macos_apns_identity.sh`, then copy it into the guest:
     ```bash
     sudo mkdir -p /private/var/db/virtualmac-auth
     sudo cp apns_identity.p12 /private/var/db/virtualmac-auth/apns_identity.p12
     sudo cp apns_identity.pass /private/var/db/virtualmac-auth/apns_identity.pass
     sudo chown root:wheel /private/var/db/virtualmac-auth/apns_identity.*
     sudo chmod 600 /private/var/db/virtualmac-auth/apns_identity.*
     sudo launchctl kickstart -k system/com.apple.apsd
     ```
     `libvirtualmac_apple_auth.dylib`'s `APSKeychainClientIdentityProvider` hook will automatically load that P12!

5. **Keychain `-34018` / `-25308` or `accountsd` failing to persist account**:
   - Confirm `accountsd` actually loaded `libvirtualmac_apple_auth.dylib` via `vmmap`. Because `accountsd` has `flags=0x2000(library-validation)`, it ONLY loads an ad-hoc dylib when `amfi_get_out_of_my_way=0x1` is active in `nvram boot-args`!
   - Also check `SecItemCopyMatching` / `SecAccessControlCreateWithFlags` if macOS 27 `secd` rejects `SecAccessControl` before `SecItemAdd` is even called.

6. **`cdpd` hangs on passcode / Octagon / "Approve this Mac"**:
   - Verify `cdpd` loaded `libvirtualmac_apple_auth.dylib` via `vmmap` and check `CDPDClientHandler` / `CDPDStateMachine` selectors in `/System/Library/PrivateFrameworks/CoreCDPInternal.framework/CoreCDPInternal` on macOS 27.3.1.

7. **Clean Escape Hatch (Disable Everything Instantly Inside Guest)**:
   ```bash
   sudo touch /private/var/db/virtualmac-auth/disable_auth_compat
   sudo vmhostauth disable
   sudo launchctl bootout system/com.mac.virtual.anisetted
   ```
