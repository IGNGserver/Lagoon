import Foundation

/// Link-scoped browser credentials. Only the SSH transport can open an HTTP
/// connection and each connection checks the exact managed listener first.
struct DSHGateway: Sendable {
    let http: any SSHHTTPClient
    private let cookie: String

    enum Failure: Error, Equatable {
        case arguments, unavailable, rejected
    }

    static func attach(_ harness: DeviceHarness, lease: any SSHLease) async throws -> DSHGateway {
        let command = try DSHLaunch.command(harness)
        // Only repeat a rejected token exchange, never retry a mutation.
        for attempt in 0...1 {
            let result = try await lease.exec(command)
            let launch = try DSHLaunch(result)
            let http = try lease.http(port: launch.port, pid: launch.pid, stateDirectory: launch.directory)
            do {
                let response = try await http.request("GET", "/?token=\(launch.token)",
                    headers: ["Accept": "text/html,application/xhtml+xml"])
                if let pair = try cookie(response) { return DSHGateway(http: http, cookie: pair) }
                let api = try await http.request("GET", "/connect?token=\(launch.token)&interactions=answer")
                guard let pair = try cookie(api) else { throw ClientFailure.unauthorized }
                return DSHGateway(http: http, cookie: pair)
            } catch ClientFailure.unauthorized where attempt == 0 {
                try Task.checkCancellation()
            }
        }
        throw ClientFailure.unauthorized
    }

    private static func cookie(_ response: SSHHTTPResponse) throws -> String? {
        if response.status == 401 { throw ClientFailure.unauthorized }
        guard (200...399).contains(response.status) else { throw ClientFailure.rejected(response.status) }
        guard let value = response.headers["set-cookie"]?.split(separator: ";", maxSplits: 1).first else { return nil }
        let pair = value.trimmingCharacters(in: .whitespaces)
        guard pair.utf8.count <= 8192,
              pair.range(of: #"^dsh-auth-[A-Za-z0-9_-]+=[A-Za-z0-9._~-]+$"#, options: .regularExpression) != nil,
              !pair.contains("\n"), !pair.contains("\r")
        else { throw ClientFailure.invalidResponse }
        return pair
    }

    func socket() async throws -> any SSHStream {
        try await http.webSocket("/api/remote.mux", headers: ["Cookie": cookie])
    }

    func call(_ method: String, _ args: JSON = [:]) async throws -> JSON {
        let id = UUID().uuidString
        let frame: JSON = ["type": "client-request", "rpcId": .string(id), "method": .string(method), "payload": ["args": args]]
        let response = try await http.request("POST", "/api/\(method)", body: frame.encoded(),
            headers: ["Content-Type": "application/json; charset=utf-8", "Cookie": cookie])
        if response.status == 401 { throw ClientFailure.unauthorized }
        guard (200...299).contains(response.status) else { throw ClientFailure.rejected(response.status) }
        let reply = try JSON(data: response.body)
        guard reply["type"] == "server-response", reply["rpcId"].string == id, let ok = reply["result"]["ok"].bool else {
            throw ClientFailure.invalidResponse
        }
        guard ok else { throw Self.failure(reply["result"]["error"]["code"].text) }
        return reply["result"]["value"]
    }

    static func failure(_ code: String) -> Failure {
        switch code {
        case "gateway/arguments-invalid": .arguments
        case "gateway/lookup-unavailable", "gateway/method-not-found", "gateway/method-unavailable": .unavailable
        default: .rejected
        }
    }

    func change(session: String, sequence: Int64, index: Int? = nil) async throws -> JSON {
        var components = URLComponents()
        components.path = index == nil ? "/api/changes.summary" : "/api/changes.diff"
        var query = [URLQueryItem(name: "sessionId", value: session), URLQueryItem(name: "seq", value: String(sequence))]
        if let index { query.append(URLQueryItem(name: "index", value: String(index))) }
        components.queryItems = query
        guard let path = components.string?.replacingOccurrences(of: "+", with: "%2B") else { throw ClientFailure.invalidInput }
        let response = try await http.request("GET", path, headers: ["Cookie": cookie])
        guard (200...299).contains(response.status) else {
            if [404, 410].contains(response.status) { throw ClientFailure.expired }
            throw ClientFailure.rejected(response.status)
        }
        return try JSON(data: response.body)
    }
}

struct DSHLaunch {
    let directory: String
    let pid: Int
    let port: Int
    let token: String

    init(_ result: Data) throws {
        guard let row = try? JSON(data: result), let pid = row["pid"].int, (2...2_147_483_647).contains(pid),
              let port = row["port"].int, (1...65535).contains(port),
              let directory = row["directory"].string, [".lagoon-ssh-dsh", ".dsh-app-remote"].contains(directory),
              let token = row["token"].string, (1...4096).contains(token.utf8.count),
              token.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 95, 126].contains($0) })
        else { throw AdapterError.dshLaunch }
        self.directory = directory
        self.pid = Int(pid)
        self.port = Int(port)
        self.token = token
    }

    static func command(_ harness: DeviceHarness) throws -> String {
        var executable = harness.launchCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        if executable.hasSuffix(" web") { executable.removeLast(4) }
        if executable.isEmpty { executable = "dsh" }
        if executable != "dsh" { _ = try AgentInput.directory(executable) }
        let cwd = harness.workingDirectory
        if !cwd.isEmpty { _ = try AgentInput.directory(cwd) }
        return try SSHRemote.command(script, ["executable": executable, "cwd": cwd])
    }

    // Share Android's lock, fingerprint and PID generation records. Never signal
    // an old process or alter a legacy directory. Only start when no live
    // managed instance conflicts with the user's explicit connection settings.
    static let script = #"""
import base64, fcntl, json, os, re, shutil, stat, subprocess, sys, time
os.umask(0o077)
os.environ.update(LC_ALL='C', NO_COLOR='1')
args=json.loads(base64.b64decode(sys.argv[1], validate=True))
home=os.environ['HOME']
def require(test):
    if not test: raise ValueError()
def checked(path, directory=False):
    try: info=os.lstat(path)
    except FileNotFoundError: return False
    require(info.st_uid==os.getuid() and not info.st_mode & 0o022)
    require(stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode) and info.st_nlink==1)
    return True
def read(path, tail=False):
    if not checked(path): return ''
    with open(path,'rb') as f:
        if tail: f.seek(max(0,os.fstat(f.fileno()).st_size-65536))
        value=f.read(65537)
        require(len(value)<=65536)
        return value.decode('utf-8','replace').strip()
def stamp(pid):
    if sys.platform.startswith('linux'):
        with open('/proc/%s/stat'%pid,'rb') as f: return f.read().rsplit(b') ',1)[1].split()[19].decode()
    return ' '.join(subprocess.check_output(['/bin/ps','-p',str(pid),'-o','lstart='],timeout=3).decode().split())
def announce(folder, pid):
    log=read(os.path.join(folder,'web.log'),True)
    match=re.search(r'(?:^|\s)http://(?:127\.0\.0\.1|localhost):([0-9]{1,5})/\?token=([a-zA-Z0-9._~-]+)(?=\s|$)',log)
    if not match: return False
    print(json.dumps(dict(directory=os.path.basename(folder),pid=pid,port=int(match[1]),token=match[2])))
    return True
def main():
    require(os.path.isabs(home))
    binary=args['executable']; cwd=args['cwd']; command=binary+' web'
    require(binary=='dsh' or os.path.isabs(binary))
    require(not cwd or os.path.isabs(cwd))
    folder=os.path.join(home,'.lagoon-ssh-dsh')
    if not checked(folder,True): os.mkdir(folder,0o700)
    require(os.lstat(folder).st_mode & 0o077 == 0)
    guard=os.path.join(folder,'.bootstrap.guard')
    checked(guard)
    lock=os.open(guard,os.O_CREAT|os.O_APPEND|os.O_WRONLY|os.O_NOFOLLOW,0o600)
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    marker=os.path.join(folder,'.bootstrap.lock')
    stream=os.open(marker,os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW,0o600)
    try:
        os.write(stream,str(os.getpid()).encode())
        boot=''
        if sys.platform.startswith('linux'):
            with open('/proc/sys/kernel/random/boot_id') as f: boot=f.read().strip()
        exe=shutil.which(binary)
        fp=''
        if exe and binary=='dsh':
            target=os.path.realpath(exe)
            info=os.stat(target)
            fp='%s|%s:%s'%(target,int(info.st_mtime),info.st_size)
        for d in [folder,os.path.join(home,'.dsh-app-remote')]:
            if not checked(d,True): continue
            def value(name): return read(os.path.join(d,'web.'+name))
            pid=value('pid')
            if not pid.isdigit() or not 1<int(pid)<=2147483647: continue
            try: live=stamp(int(pid))
            except (FileNotFoundError, ProcessLookupError, subprocess.CalledProcessError): continue
            if live!=' '.join(value('st').split()) or value('boot') not in ('',boot): continue
            same=value('cmd')==command and value('cwd')==cwd
            if d==folder: require(same and (not fp or value('ver')==fp))
            if same:
                for _ in range(10):
                    if announce(d,int(pid)): return
                    time.sleep(0.1)
                raise ValueError()
        require(exe and os.path.isdir(cwd or home))
        def save(name, value):
            path=os.path.join(folder,'web.'+name)
            checked(path)
            with open(path,'w') as f: f.write(value)
        for name in ('pid','st','boot','ver','cmd','cwd','log'): checked(os.path.join(folder,'web.'+name))
        save('cmd',command); save('cwd',cwd); save('ver',fp)
        if boot: save('boot',boot)
        with open(os.path.join(folder,'web.log'),'wb') as log:
            process=subprocess.Popen([exe,'web','--host','127.0.0.1','--port','0','--no-open'],
                cwd=cwd or home, stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT,
                start_new_session=True,close_fds=True)
        save('pid',str(process.pid))
        save('st',stamp(process.pid))
        for _ in range(250):
            require(process.poll() is None)
            if announce(folder,process.pid): return
            time.sleep(0.1)
        raise ValueError()
    finally:
        if os.fstat(stream).st_ino==os.lstat(marker).st_ino: os.unlink(marker)
        os.close(stream)
try: main()
except Exception: sys.exit(1)
"""#
}
