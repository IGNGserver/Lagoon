# SSH transport

The Lagoon app opens only the configured SSH endpoint. The Live Activity extension has no SSH or HTTP dependency. Each harness holds a lease on the authenticated device connection. The last lease closes the connection. Changing a saved credential generation or the pinned endpoint retires the old connection.

Before sending login credentials, the app compares both the host key algorithm and its OpenSSH SHA256 fingerprint with the accepted pin. The initial inspection performs only the SSH handshake. SFTP reads and listings are limited to the canonical workspace, and command channels run without a PTY.

OpenCode and DSH HTTP, SSE and WebSocket requests use an SSH exec channel for each socket. The remote Python helper checks the service registration or managed process state, makes an anonymous HTTP request, verifies the accepted TCP connection against the process and checks the registration again. Only a successful proof on that same connection permits sending credentials and requests. The helper needs Python 3 and process visibility through Linux `/proc` (including WSL) or macOS `ps` and `lsof`. Missing proof, a changed registration or a service unable to keep the socket open stops the request. There is no direct HTTP fallback.

## Apple builds

On an Apple silicon Mac with Xcode 27 selected, run this once before building and again when the native pins change.

```sh
bash ios/TransportDependencies/prepare.sh "$HOME/.build/Lagoon/iOS/ssh"
```

The script verifies pinned libssh2 1.11.1 and OpenSSL 3.5.10 source archives, builds static arm64 libraries for `iphoneos` and `iphonesimulator`, and places their headers and Clang module map under the same root. Use an absolute scratch directory outside the checkout without spaces. If you change the path, set `LAGOON_SSH_ROOT` in `ios/Config/Local.xcconfig` or as an Xcode build setting. No signing identity is needed for this step.

SwiftPM resolves SwiftNIO 2.106.1 from the checked-in Xcode workspace lockfile. Its HTTP/1.1 and WebSocket codecs process the in-memory stream. The transport does not open a local proxy or use a shared cookie store.

## Linux verification

Use x86_64 Linux, Swift 6.4, Python 3.14 with venv, a C toolchain, Make, Perl, curl and shasum. The following command stages the portable sources in scratch, builds the same SSH libraries and Swift dependencies, then runs the platform-independent suites against an isolated SSH and OpenCode fixture. The fixture accepts only the expected commands and a read-only disposable file. All credentials are generated for the run. The iPhone and iPad UI, app bundle and Live Activity still require Xcode.

```sh
bash ios/TransportDependencies/test-linux.sh "$HOME/.build/Lagoon/ios-transport"
```

When upgrading dependencies, verify the source hashes in `prepare.sh`, update the Xcode package reference, workspace `Package.resolved` and `LinuxPackage.swift` together, and refresh the bundled [license notices](../Lagoon/Transport/ThirdPartyNotices.txt). Run the portable suite and both connected simulator journeys before shipping.
