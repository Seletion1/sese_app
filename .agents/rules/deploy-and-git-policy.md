---
trigger: always_on
description: Post-task testing, Cloud Functions deployment, Git push, and Flutter AAB/Web build boundaries.
---

# Post-Task Testing, Deploy & Git Policy

After completing any code changes in this workspace:

1. **Always run relevant tests & static analysis** before finishing (`npm test` for `functions/`, `flutter analyze --no-pub` / `flutter test --no-pub` for Flutter apps).
2. **Build and deploy Cloud Functions when modified:** If any files under `functions/` were edited, run `npm run build` / `npm test` in `functions/` and deploy only the modified/added Cloud Functions via `firebase deploy --only functions:<name> --non-interactive` (unless the user specifies otherwise).
3. **Never run Flutter `.aab` or Flutter web builds (`flutter build appbundle`, `flutter build web`):** The user builds release `.aab` and Flutter web artifacts themselves.
4. **Always commit and push Git changes when done:** Stage the modified/added files cleanly, commit with a clear message, and push to the remote branch (`origin/main`) once verified.
