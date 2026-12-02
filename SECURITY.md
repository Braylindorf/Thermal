# Security Policy

## Architecture & Trust Boundary

Thermal separates unprivileged reading from privileged fan control:

- **Menu bar app (`Thermal`):** Runs as the logged-in user with no elevated privileges. Reads fan speeds and temperatures via a read-only `AppleSMC` IOKit connection. Makes zero network connections.
- **Privileged helper (`dev.braylin.Thermal.helper`):** Installed as `root:wheel` (`0755`) in `/Library/PrivilegedHelperTools/` with a launchd plist (`0644`) in `/Library/LaunchDaemons/`. Exposes only four XPC methods (`getState`, `setFanAuto`, `setFanTarget`, `setAllFansAuto`). It cannot write arbitrary SMC keys, touch files, or execute commands.
- **Helper-enforced invariants:**
  - Admits one XPC session at a time, restricted to the active console user (`SCDynamicStoreCopyConsoleUser`).
  - Clamps every requested RPM to the hardware-rated `F<n>Mn...F<n>Mx` range read fresh from the SMC.
  - Returns all fans to macOS automatic control on client disconnect, quit, crash, 30-second heartbeat timeout, or helper shutdown.
  - Enforces a 102 °C thermal failsafe (resuming below 85 °C) against plausible SMC temperature sensors; Full Blast is never overridden.
  - Exits automatically when all fans are on Auto, no client session is open and nothing is left to watch.

### Ad-Hoc Signing Note

Until official releases are signed with an Apple Developer ID, the helper cannot cryptographically authenticate the calling app's publisher. Another process running as the active console user could connect to the helper's Mach service, which is why all safety limits (rated bounds, watchdog, thermal failsafe, no arbitrary writes) are enforced strictly inside the helper itself.

## Reporting a Vulnerability

If you discover a security or hardware-safety vulnerability in Thermal (especially in the privileged helper, installation script, or SMC write path), please report it privately using **GitHub Security Advisories** ("Report a vulnerability" in the repository's **Security** tab) rather than opening a public issue.
