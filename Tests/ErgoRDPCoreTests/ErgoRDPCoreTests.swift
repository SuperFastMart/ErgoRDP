import Foundation
import SQLite3
import Testing
@testable import ErgoRDPCore

// A made-up file in the same shape RDCMan 3.1 writes: UTF-8 with a BOM, CRLF line endings,
// file-scoped credential profiles, nested groups, and DPAPI password blobs that must be ignored.
private let sampleRDG: Data = {
    let xml = """
    <?xml version="1.0" encoding="utf-8"?>
    <RDCMan programVersion="3.1" schemaVersion="3">
      <file>
        <credentialsProfiles>
          <credentialsProfile inherit="None">
            <profileName scope="Local">corp\\admin</profileName>
            <userName>admin</userName>
            <password>AQAAANCMnd8BFdERjHoAwE/Cl+sBAAAA</password>
            <domain>corp</domain>
          </credentialsProfile>
        </credentialsProfiles>
        <properties>
          <expanded>True</expanded>
          <name>Example</name>
        </properties>
        <group>
          <properties>
            <expanded>False</expanded>
            <name>Datacentre</name>
          </properties>
          <logonCredentials inherit="None">
            <profileName scope="File">corp\\admin</profileName>
          </logonCredentials>
          <group>
            <properties>
              <name>Hosts</name>
            </properties>
            <server>
              <properties>
                <displayName>HV01</displayName>
                <name>192.0.2.10</name>
                <comment>Hypervisor</comment>
              </properties>
            </server>
            <server>
              <properties>
                <name>192.0.2.11</name>
              </properties>
              <logonCredentials inherit="FromParent" />
              <connectionSettings inherit="None">
                <connectToConsole>True</connectToConsole>
                <port>3390</port>
              </connectionSettings>
              <remoteDesktop inherit="None">
                <sameSizeAsClientArea>False</sameSizeAsClientArea>
                <fullScreen>False</fullScreen>
                <size>1280 x 1024</size>
              </remoteDesktop>
            </server>
          </group>
        </group>
        <group>
          <properties>
            <name>Branch</name>
          </properties>
          <logonCredentials inherit="None">
            <profileName scope="Local">Custom</profileName>
            <userName>jane</userName>
            <password>AQAAANCMnd8BFdERjHoAwE/Cl+sBAAAA</password>
            <domain>branch.example</domain>
          </logonCredentials>
          <gatewaySettings inherit="None">
            <enabled>True</enabled>
            <hostName>gw.example.com</hostName>
          </gatewaySettings>
          <server>
            <properties>
              <displayName>BR-DC01</displayName>
              <name>198.51.100.5</name>
            </properties>
          </server>
          <server>
            <properties>
              <name>198.51.100.6</name>
            </properties>
            <logonCredentials inherit="None">
              <profileName scope="Global">not-in-this-file</profileName>
            </logonCredentials>
          </server>
        </group>
        <server>
          <properties>
            <name>loose.example.com</name>
          </properties>
        </server>
      </file>
      <connected />
    </RDCMan>
    """.replacingOccurrences(of: "\n", with: "\r\n")
    return Data([0xEF, 0xBB, 0xBF]) + Data(xml.utf8)
}()

/// Parents are weak references: keep the returned file node alive while using its servers.
private func sample() throws -> RDGNode {
    try RDGParser.parse(data: sampleRDG)
}

private func server(_ file: RDGNode, _ address: String) throws -> RDGNode {
    try #require(file.servers.first { $0.name == address })
}

@Suite struct ParsingTests {
    @Test func readsTreeInFileOrder() throws {
        let file = try sample()
        #expect(file.kind == .file)
        #expect(file.title == "Example")
        #expect(file.children.map(\.title) == ["Datacentre", "Branch", "loose.example.com"])
        #expect(file.children.map(\.kind) == [.group, .group, .server])
        #expect(file.servers.map(\.name) == ["192.0.2.10", "192.0.2.11", "198.51.100.5", "198.51.100.6", "loose.example.com"])
    }

    @Test func readsServerProperties() throws {
        let file = try sample()
        let hv = try server(file, "192.0.2.10")
        #expect(hv.title == "HV01")
        #expect(hv.comment == "Hypervisor")
        #expect(hv.path == ["Example", "Datacentre", "Hosts", "HV01"])
        // A server without a display name is shown by its address.
        #expect(try server(file, "192.0.2.11").title == "192.0.2.11")
    }

    @Test func readsExpandedFlags() throws {
        let file = try sample()
        #expect(file.expanded)
        #expect(file.children[0].expanded == false)
    }

    @Test func readsProfilesWithoutPasswords() throws {
        let file = try sample()
        #expect(file.credentialsProfiles == [
            CredentialsProfile(name: "corp\\admin", scope: "Local", userName: "admin", domain: "corp")
        ])
    }

    @Test func rejectsOtherFiles() {
        #expect(throws: RDGParseError.notRDCMan) {
            try RDGParser.parse(data: Data("<plist><dict/></plist>".utf8))
        }
        #expect(throws: RDGParseError.noFile) {
            try RDGParser.parse(data: Data("<RDCMan schemaVersion=\"3\"/>".utf8))
        }
        #expect(throws: RDGParseError.self) {
            try RDGParser.parse(data: Data("not xml at all".utf8))
        }
    }

    @Test func refusesFilesThatAreDangerousToRead() {
        func problem(_ text: String, encoding: String.Encoding = .utf8) -> RDGParseError? {
            do { _ = try RDGParser.parse(data: text.data(using: encoding)!); return nil } catch { return error as? RDGParseError }
        }
        func isUnsafe(_ error: RDGParseError?) -> Bool {
            if case .unsafe = error { return true }
            return false
        }
        let body = "<RDCMan programVersion=\"3.1\" schemaVersion=\"3\"><file><properties><name>&a;</name></properties></file></RDCMan>"
        // Text that expands as it is read ("billion laughs").
        #expect(isUnsafe(problem("<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY a \"aaaa\">]>" + body)))
        // The same, hidden from a plain search by the text encoding.
        #expect(isUnsafe(problem("<?xml version=\"1.0\" encoding=\"utf-16\"?><!DOCTYPE x [<!ENTITY a \"aaaa\">]>" + body, encoding: .utf16)))
        #expect(isUnsafe(problem("<?xml version=\"1.0\" encoding=\"UTF-7\"?>+ADwAIQ-DOCTYPE x+AD4-" + body)))
        // Nesting deep enough to exhaust the stack.
        let deep = String(repeating: "<group>", count: 5_000) + String(repeating: "</group>", count: 5_000)
        #expect(isUnsafe(problem("<RDCMan><file>" + deep + "</file></RDCMan>")))
        // An ordinary file in the encodings RDCMan and editors produce still opens.
        let plain = "<?xml version=\"1.0\" encoding=\"utf-8\"?><RDCMan programVersion=\"3.1\" schemaVersion=\"3\"><file><properties><name>Café</name></properties></file></RDCMan>"
        #expect(problem(plain) == nil)
        #expect(problem(plain.replacingOccurrences(of: "utf-8", with: "utf-16"), encoding: .utf16) == nil)
    }

    @Test func parsesSizes() {
        #expect(RDGParser.parseSize("1024 x 768")?.width == 1024)
        #expect(RDGParser.parseSize("1024 x 768")?.height == 768)
        #expect(RDGParser.parseSize("1920x1080")?.height == 1080)
        #expect(RDGParser.parseSize("big") == nil)
        #expect(RDGParser.parseSize("0 x 0") == nil)
    }
}

@Suite struct LogonTests {
    @Test func inheritsProfileThroughNestedGroups() throws {
        let file = try sample()
        let logon = try #require(try server(file, "192.0.2.10").resolveLogon().logon)
        #expect(logon.userName == "admin")
        #expect(logon.domain == "corp")
        #expect(logon.account == "corp\\admin")
        #expect(logon.definedOn == "Datacentre")
        #expect(logon.inherited)
        #expect(logon.profileName == "corp\\admin")
    }

    @Test func inheritFromParentIsNotAnOverride() throws {
        // <logonCredentials inherit="FromParent" /> must fall through to the group.
        let file = try sample()
        let logon = try #require(try server(file, "192.0.2.11").resolveLogon().logon)
        #expect(logon.account == "corp\\admin")
    }

    @Test func readsCustomLogonOnGroup() throws {
        let file = try sample()
        let logon = try #require(try server(file, "198.51.100.5").resolveLogon().logon)
        #expect(logon.account == "branch.example\\jane")
        #expect(logon.profileName == nil)
    }

    @Test func reportsProfileTheFileDoesNotDefine() throws {
        let file = try sample()
        let resolution = try server(file, "198.51.100.6").resolveLogon()
        #expect(resolution == .missingProfile(name: "not-in-this-file", definedOn: "198.51.100.6"))
        #expect(resolution.logon == nil)
    }

    @Test func noLogonAnywhere() throws {
        let file = try sample()
        #expect(try server(file, "loose.example.com").resolveLogon() == LogonResolution.none)
    }

    @Test func splitsDomainTypedIntoUserName() {
        let logon = ResolvedLogon(userName: "CORP\\Admin", domain: "")
        #expect(logon.userName == "Admin")
        #expect(logon.domain == "CORP")
        #expect(logon.accountKey == "corp\\admin")
        // A UPN stays whole.
        #expect(ResolvedLogon(userName: "jane@example.com", domain: "").account == "jane@example.com")
    }
}

@Suite struct CommandTests {
    @Test func basicServer() throws {
        let file = try sample()
        let node = try server(file, "192.0.2.10")
        let args = FreeRDPCommand.arguments(for: node, logon: node.resolveLogon().logon, password: "s3cret")
        #expect(args == [
            "/sec:nla", "/v:192.0.2.10", "/u:admin", "/d:corp", "/p:s3cret", "/t:HV01",
            "/cert:tofu", "-sdl-connection-dialog", "/size:1600x900", "+dynamic-resolution", "+clipboard",
        ])
    }

    @Test func portConsoleAndSizeFromServerSettings() throws {
        let file = try sample()
        let node = try server(file, "192.0.2.11")
        let args = FreeRDPCommand.arguments(for: node, logon: node.resolveLogon().logon, password: nil)
        #expect(args.contains("/v:192.0.2.11:3390"))
        #expect(args.contains("/admin"))
        #expect(args.contains("/size:1280x1024"))
        #expect(!args.contains { $0.hasPrefix("/p:") })
    }

    @Test func embeddedSessionFitsTheViewAndSkipsTheSeparateAppOption() throws {
        let file = try sample()
        // This server asks for 1280x1024 in the file; embedded, the view's size wins.
        let node = try server(file, "192.0.2.11")
        let options = LaunchOptions(embeddedSize: .init(width: 2401, height: 1500, scalePercent: 200), keyboardLayout: 0x809)
        let args = FreeRDPCommand.arguments(for: node, logon: node.resolveLogon().logon, password: nil, options: options)
        #expect(args.contains("/size:2400x1500"))
        #expect(!args.contains("/size:1280x1024"))
        #expect(args.contains("+dynamic-resolution"))
        #expect(args.contains("/scale-desktop:200"))
        #expect(args.contains("/scale-device:180"))
        #expect(args.contains("/kbd:layout:0x809"))
        #expect(!args.contains("-sdl-connection-dialog"))
        #expect(args.contains("/admin"))
    }

    @Test func embeddedSessionOnAStandardDisplayAddsNoScaling() throws {
        let file = try sample()
        let node = try server(file, "192.0.2.10")
        let options = LaunchOptions(embeddedSize: .init(width: 1200, height: 800, scalePercent: 100))
        let args = FreeRDPCommand.arguments(for: node, logon: nil, password: nil, options: options)
        #expect(args.contains("/size:1200x800"))
        #expect(!args.contains { $0.hasPrefix("/scale") || $0.hasPrefix("/kbd") })
    }

    @Test func inheritedGateway() throws {
        let file = try sample()
        let node = try server(file, "198.51.100.5")
        let args = FreeRDPCommand.arguments(for: node, logon: node.resolveLogon().logon, password: "x")
        #expect(args.contains("/gateway:g:gw.example.com"))
        #expect(node.effective(\.gateway)?.value.bypassLocal == false)
    }

    @Test func gatewayBypassedForLocalAddressesTriesTheServerDirectlyFirst() throws {
        let xml = """
            <RDCMan programVersion="2.93" schemaVersion="3"><file>
              <properties><name>Bypass</name></properties>
              <group>
                <properties><name>Office</name></properties>
                <gatewaySettings inherit="None">
                  <enabled>True</enabled>
                  <hostName>gw.example.com</hostName>
                  <localBypass>True</localBypass>
                </gatewaySettings>
                <server><properties><name>inside.example</name></properties></server>
              </group>
            </file></RDCMan>
            """
        let file = try RDGParser.parse(data: Data(xml.utf8))
        let node = try server(file, "inside.example")
        #expect(node.effective(\.gateway)?.value.bypassLocal == true)
        let args = FreeRDPCommand.arguments(for: node, logon: nil, password: nil)
        #expect(args.contains("/gateway:g:gw.example.com,usage-method:detect"))

        let always = RDGNode(kind: .server, name: "host")
        always.gateway = GatewaySettings(enabled: true, hostName: "gw.example.com")
        #expect(FreeRDPCommand.arguments(for: always, logon: nil, password: nil).contains("/gateway:g:gw.example.com"))
    }

    @Test func noLogonMeansNoCredentialArguments() throws {
        let file = try sample()
        let node = try server(file, "loose.example.com")
        let args = FreeRDPCommand.arguments(for: node, logon: nil, password: "ignored")
        #expect(!args.contains { $0.hasPrefix("/u:") || $0.hasPrefix("/p:") || $0.hasPrefix("/d:") })
    }

    @Test func lineBreaksInAFileCannotAddArguments() {
        // FreeRDP reads one argument per line. A crafted .rdg must not be able to inject one.
        let node = RDGNode(kind: .server, name: "host.example\n/drive:home,/Users", displayName: "Nice name\r\n/shell:cmd.exe\u{2028}/admin")
        let logon = ResolvedLogon(userName: "user\n/f", domain: "dom\u{0}ain")
        let args = FreeRDPCommand.arguments(for: node, logon: logon, password: "pass\nword")
        let payload = String(decoding: FreeRDPCommand.stdinPayload(args), as: UTF8.self)
        let lines = payload.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)

        #expect(lines.count == args.count)
        for line in lines {
            let isOption = line.hasPrefix("/") || line.hasPrefix("+") || line.hasPrefix("-")
            #expect(isOption)
        }
        #expect(!lines.contains { $0.hasPrefix("/drive") || $0.hasPrefix("/shell") || $0 == "/admin" || $0 == "/f" })
        #expect(lines.contains("/v:host.exampledrive:homeUsers"))
        #expect(lines.contains("/d:domain"))
    }

    @Test func onlyNetworkLevelAuthenticationIsEverAllowed() throws {
        // Older RDP security hands the password to whatever answers, so it must never be offered.
        let file = try sample()
        for address in ["192.0.2.10", "192.0.2.11", "198.51.100.5", "loose.example.com"] {
            let node = try server(file, address)
            let args = FreeRDPCommand.arguments(for: node, logon: node.resolveLogon().logon, password: "x")
            #expect(args.first == "/sec:nla")
            #expect(args.filter { $0.hasPrefix("/sec") } == ["/sec:nla"])
        }
    }

    @Test func hostsThatMeanSomethingElseToFreeRDPAreRefused() {
        for good in ["server01", "server01.corp.example", "192.0.2.10", "fe80::1", "[fe80::1]", "fe80::1%en0", "host_1", "host:3390", "bücher.example", "host.rdp"] {
            #expect(FreeRDPCommand.isValidHost(good), "\(good)")
        }
        for bad in ["", "   ", "|", "/tmp/socket", "host,extra", "host name", "-option", "+option", "host/path", "a\\b", "$(id)", "host;x", "host\"x"] {
            #expect(!FreeRDPCommand.isValidHost(bad), "\(bad)")
        }
        // Even if one got this far, nothing but a name reaches FreeRDP, and never first.
        let pipe = FreeRDPCommand.arguments(for: RDGNode(kind: .server, name: "|"), logon: nil, password: nil)
        #expect(pipe.contains("/v:"))
        let socket = FreeRDPCommand.arguments(for: RDGNode(kind: .server, name: "/tmp/socket"), logon: nil, password: nil)
        #expect(socket.contains("/v:tmpsocket"))
        let file = FreeRDPCommand.arguments(for: RDGNode(kind: .server, name: "server.rdp"), logon: nil, password: nil)
        #expect(file.first == "/sec:nla")
    }

    @Test func passwordsKeepTheirSpaces() {
        let node = RDGNode(kind: .server, name: "host")
        let args = FreeRDPCommand.arguments(for: node, logon: ResolvedLogon(userName: "u", domain: ""), password: " two words ")
        #expect(args.contains("/p: two words "))
    }

    @Test func newCertificatesAreRememberedUnlessAskingIsOn() {
        let node = RDGNode(kind: .server, name: "host")
        #expect(FreeRDPCommand.arguments(for: node, logon: nil, password: nil).contains("/cert:tofu"))
        let asking = FreeRDPCommand.arguments(for: node, logon: nil, password: nil, options: LaunchOptions(askAboutNewCertificates: true))
        #expect(!asking.contains { $0.hasPrefix("/cert") })
    }

    @Test func olderEncryptionIsOnlyAllowedWhenAskedFor() {
        let node = RDGNode(kind: .server, name: "host")
        #expect(!FreeRDPCommand.arguments(for: node, logon: nil, password: nil).contains { $0.hasPrefix("/tls") })
        let allowing = FreeRDPCommand.arguments(for: node, logon: nil, password: nil, options: LaunchOptions(allowOlderEncryption: true))
        #expect(allowing.contains("/tls:seclevel:0"))
        #expect(allowing.first == "/sec:nla")
    }

    @Test func gatewayHostWithCommaIsDropped() {
        let node = RDGNode(kind: .server, name: "host")
        node.gateway = GatewaySettings(enabled: true, hostName: "gw.example.com,p:leak")
        let args = FreeRDPCommand.arguments(for: node, logon: nil, password: nil)
        #expect(!args.contains { $0.hasPrefix("/gateway") })
    }

    @Test func hostArgument() {
        #expect(FreeRDPCommand.hostArgument("host", port: nil) == "host")
        #expect(FreeRDPCommand.hostArgument("host", port: 3389) == "host")
        #expect(FreeRDPCommand.hostArgument("host", port: 3390) == "host:3390")
        #expect(FreeRDPCommand.hostArgument("fe80::1", port: 3390) == "[fe80::1]:3390")
        #expect(FreeRDPCommand.hostArgument("host", port: 99999) == "host")
    }

    @Test func redactionHidesPassword() {
        let redacted = FreeRDPCommand.redacted(["/v:h", "/p:hunter2", "/u:me"])
        #expect(redacted == ["/v:h", "/p:********", "/u:me"])
    }
}

@Suite struct OutcomeTests {
    @Test func recognisesRefusedSignIn() {
        let line = "[10:00:00:000] [1:2] [ERROR][com.freerdp.core] - [nla_recv_pdu]: ERRCONNECT_LOGON_FAILURE [0x00020014]"
        #expect(FreeRDPOutcome.authFailure(in: line) == "The user name or password was rejected.")
        #expect(FreeRDPOutcome.authFailure(in: "x ERRCONNECT_ACCOUNT_LOCKED_OUT y") == "The account is locked out.")
        #expect(FreeRDPOutcome.authFailure(in: "x ERRCONNECT_PASSWORD_CERTAINLY_EXPIRED y") == "The password has expired.")
    }

    @Test func unreachableHostIsNotAnAuthFailure() {
        let line = "[10:57:01:830] [66062:6e6ff001] [ERROR][com.freerdp.core.nego] - [nego_connect]: Failed to connect"
        #expect(FreeRDPOutcome.authFailure(in: line) == nil)
        #expect(FreeRDPOutcome.errorMessage(in: line) == "Failed to connect")
    }

    @Test func infoLinesAreNotErrors() {
        let line = "[10:57:00:969] [1:2] [INFO][com.freerdp.client.SDL] - [winpr_LogOutputFunction]: Created renderer: metal"
        #expect(FreeRDPOutcome.errorMessage(in: line) == nil)
    }

    @Test func recognisesEstablishedSession() {
        // Captured from FreeRDP 3.34 connecting to a local test server.
        let line = "[11:08:51:359] [68784:6be5f001] [INFO][com.freerdp.gdi] - [gdi_init_ex]: Local framebuffer format  PIXEL_FORMAT_BGRA32"
        #expect(FreeRDPOutcome.sessionEstablished(in: line))
        #expect(!FreeRDPOutcome.sessionEstablished(in: "[11:08:51:261] [1:2] [WARN][com.freerdp.crypto] - [tls_verify_certificate]: checking"))
    }

    @Test func recognisesChangedCertificate() {
        // Captured from FreeRDP 3.34 after the test server was given a new certificate.
        let changed = "[11:16:30:761] [70893:6ebdf001] [ERROR][com.freerdp.crypto] - [tls_print_certificate_error]: @    WARNING: NEW HOST IDENTIFICATION!     @"
        #expect(FreeRDPOutcome.certificateChanged(in: changed))
        // First contact prints a different banner and is accepted without asking.
        let firstContact = "[11:14:58:723] [70485:6eb0f001] [ERROR][com.freerdp.crypto] - [tls_print_new_certificate_warn]: @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @"
        #expect(!FreeRDPOutcome.certificateChanged(in: firstContact))
        // Certificate notices are not the reason a session ended.
        #expect(FreeRDPOutcome.errorMessage(in: firstContact) == nil)
        #expect(FreeRDPOutcome.errorMessage(in: changed) == nil)
    }

    @Test func recognisesPlainMessages() {
        #expect(FreeRDPOutcome.isPlainMessage("The connection failed."))
        #expect(!FreeRDPOutcome.isPlainMessage("[11:08:18:580] [1:2] [ERROR][com.freerdp.client.SDL] - [handleShow]: ERRCONNECT_CONNECT_FAILED [0x00020006]"))
        #expect(!FreeRDPOutcome.isPlainMessage(""))
    }

    @Test func exitCodes() {
        #expect(FreeRDPOutcome.endedNormally(exitCode: 0))
        #expect(FreeRDPOutcome.endedNormally(exitCode: 11))
        #expect(!FreeRDPOutcome.endedNormally(exitCode: 141))
    }
}

@Suite struct PasswordStoreTests {
    @Test func memoryStoreRoundTrip() {
        let store = MemoryPasswordStore()
        #expect(store.password(for: "corp\\admin") == nil)
        store.setPassword("a", for: "corp\\admin")
        #expect(store.password(for: "corp\\admin") == "a")
        store.deletePassword(for: "corp\\admin")
        #expect(store.password(for: "corp\\admin") == nil)
    }
}

@Suite struct SignInGateTests {
    private let account = "corp\\admin"

    @Test func unprovenPasswordIsTriedOnOneServerFirst() {
        var gate = SignInGate<Int>()
        #expect(gate.request([1, 2, 3, 4], account: account) == [1])
        #expect(gate.isWaiting(2) && gate.isWaiting(3) && gate.isWaiting(4))
        #expect(!gate.isWaiting(1))
        // Asking again while the trial is in flight starts nothing more.
        #expect(gate.request([5], account: account) == [])
        #expect(gate.request([1, 2], account: account) == [])
    }

    @Test func restStartOnceTheTrialSignsIn() {
        var gate = SignInGate<Int>()
        _ = gate.request([1, 2, 3], account: account)
        #expect(gate.established(1, account: account) == [2, 3])
        #expect(!gate.isWaiting(2))
        // The password is now proven, so later requests start straight away.
        #expect(gate.request([4, 5], account: account) == [4, 5])
    }

    @Test func refusalStartsNothingElse() {
        var gate = SignInGate<Int>()
        _ = gate.request([1, 2, 3, 4, 5, 6], account: account)
        #expect(gate.refuse(account: account) == [2, 3, 4, 5, 6])
        #expect(!gate.isWaiting(2))
        #expect(gate.refused.contains(account))
        // The trial ending afterwards must not promote anyone.
        #expect(gate.endedWithoutSigningIn(1, account: account) == [])
        // And nothing starts until the password is entered again.
        #expect(gate.request([2, 3], account: account) == [])
    }

    @Test func newPasswordIsTriedOnOneServerAgain() {
        var gate = SignInGate<Int>()
        _ = gate.request([1, 2], account: account)
        gate.refuse(account: account)
        gate.passwordChanged(account: account)
        #expect(gate.request([1, 2], account: account) == [1])
    }

    @Test func refusalOfAProvenPasswordUnprovesIt() {
        var gate = SignInGate<Int>()
        _ = gate.request([1], account: account)
        _ = gate.established(1, account: account)
        gate.refuse(account: account)
        gate.passwordChanged(account: account)
        #expect(gate.request([2, 3], account: account) == [2])
    }

    @Test func unreachableTrialHandsOverToTheNextServer() {
        var gate = SignInGate<Int>()
        _ = gate.request([1, 2, 3], account: account)
        // Server 1 is down: that proves nothing, so server 2 becomes the trial, alone.
        #expect(gate.endedWithoutSigningIn(1, account: account) == [2])
        #expect(gate.isWaiting(3))
        #expect(gate.established(2, account: account) == [3])
    }

    @Test func accountsAreIndependent() {
        var gate = SignInGate<Int>()
        #expect(gate.request([1, 2], account: "a") == [1])
        #expect(gate.request([3, 4], account: "b") == [3])
        gate.refuse(account: "a")
        #expect(gate.established(3, account: "b") == [4])
    }

    @Test func cancelledServersNeverStart() {
        var gate = SignInGate<Int>()
        _ = gate.request([1, 2, 3], account: account)
        gate.cancelWaiting([2])
        #expect(gate.established(1, account: account) == [3])
    }

    @Test func endOfANonTrialSessionChangesNothing() {
        var gate = SignInGate<Int>()
        _ = gate.request([1, 2], account: account)
        #expect(gate.endedWithoutSigningIn(99, account: account) == [])
        #expect(gate.isWaiting(2))
    }
}

@Suite struct EditingTests {
    /// Writes the sample to a temporary file, so edits can be saved and read back.
    private func editableSample() throws -> (file: RDGNode, url: URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        try sampleRDG.write(to: url)
        return (try RDGParser.parse(contentsOf: url), url)
    }

    private func group(_ file: RDGNode, _ name: String) throws -> RDGNode {
        try #require(file.allNodes.first { $0.kind == .group && $0.name == name })
    }

    @Test func addedServerSurvivesSaveAndReload() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let hosts = try group(file, "Hosts")
        let added = try hosts.addServer(address: " 192.0.2.50 ", displayName: "HV03", comment: "New hypervisor")
        #expect(added.name == "192.0.2.50")
        #expect(added.resolveLogon().logon?.account == "corp\\admin")
        try file.save()

        let reloaded = try RDGParser.parse(contentsOf: url)
        let server = try server(reloaded, "192.0.2.50")
        #expect(server.title == "HV03")
        #expect(server.comment == "New hypervisor")
        #expect(server.path == ["Example", "Datacentre", "Hosts", "HV03"])
        // It inherits the group's account like its neighbours.
        #expect(server.resolveLogon().logon?.account == "corp\\admin")
        #expect(reloaded.servers.count == file.servers.count)
    }

    @Test func savingKeepsWhatErgoRDPDoesNotUnderstand() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        try group(file, "Hosts").addServer(address: "192.0.2.51")
        try file.save()
        let text = try String(contentsOf: url, encoding: .utf8)
        // Encrypted passwords, profiles and RDCMan's own bookkeeping are all still there.
        #expect(text.contains("AQAAANCMnd8BFdERjHoAwE/Cl+sBAAAA"))
        #expect(text.contains("credentialsProfile"))
        #expect(text.contains("<connected"))
        #expect(text.contains("programVersion=\"3.1\""))
        #expect(text.contains("gw.example.com"))
    }

    @Test func settingAnAccountOnAGroupAppliesToItsServers() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let hosts = try group(file, "Hosts")
        try hosts.setLogon(.account(userName: "svc-hyperv", domain: "corp"))
        #expect(try server(file, "192.0.2.10").resolveLogon().logon?.account == "corp\\svc-hyperv")
        try file.save()

        let reloaded = try RDGParser.parse(contentsOf: url)
        let logon = try #require(try server(reloaded, "192.0.2.10").resolveLogon().logon)
        #expect(logon.account == "corp\\svc-hyperv")
        #expect(logon.definedOn == "Hosts")
        // No password is ever written by ErgoRDP.
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("<password></password>") || text.contains("<password/>") || text.contains("<password />"))
    }

    @Test func returningToInheritRestoresTheParentAccount() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let hosts = try group(file, "Hosts")
        try hosts.setLogon(.account(userName: "someone", domain: "else"))
        try hosts.setLogon(.inherit)
        try file.save()
        let reloaded = try RDGParser.parse(contentsOf: url)
        #expect(try server(reloaded, "192.0.2.10").resolveLogon().logon?.account == "corp\\admin")
    }

    @Test func overridingOneServerLeavesItsNeighboursAlone() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        try server(file, "192.0.2.10").setLogon(.account(userName: "local-admin", domain: ""))
        try file.save()
        let reloaded = try RDGParser.parse(contentsOf: url)
        #expect(try server(reloaded, "192.0.2.10").resolveLogon().logon?.account == "local-admin")
        #expect(try server(reloaded, "192.0.2.11").resolveLogon().logon?.account == "corp\\admin")
    }

    @Test func renamingAndRemoving() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let target = try server(file, "192.0.2.10")
        try target.update(name: "192.0.2.99", displayName: "", comment: nil)
        try server(file, "198.51.100.5").remove()
        try group(file, "Datacentre").update(name: "DC One")
        try file.save()

        let reloaded = try RDGParser.parse(contentsOf: url)
        let renamed = try server(reloaded, "192.0.2.99")
        #expect(renamed.title == "192.0.2.99")
        #expect(renamed.comment == nil)
        #expect(!reloaded.servers.contains { $0.name == "198.51.100.5" })
        #expect(!reloaded.servers.contains { $0.name == "192.0.2.10" })
        #expect(reloaded.children.first?.title == "DC One")
    }

    @Test func groupsHoldServersOrGroupsButNotBoth() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let datacentre = try group(file, "Datacentre") // holds the group "Hosts"
        let hosts = try group(file, "Hosts")           // holds servers
        #expect(!datacentre.canAddServer)
        #expect(datacentre.canAddGroup)
        #expect(hosts.canAddServer)
        #expect(!hosts.canAddGroup)
        #expect(throws: RDGEditError.self) { try datacentre.addServer(address: "192.0.2.77") }
        #expect(throws: RDGEditError.self) { try hosts.addGroup(name: "Nested") }
        #expect(throws: RDGEditError.emptyName) { try hosts.addServer(address: "   ") }
    }

    @Test func movingWithinAGroupReorders() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let hosts = try group(file, "Hosts")
        let second = try server(file, "192.0.2.11")
        try second.move(to: hosts, at: 0)
        #expect(hosts.children.map(\.name) == ["192.0.2.11", "192.0.2.10"])
        try file.save()
        #expect(try group(try RDGParser.parse(contentsOf: url), "Hosts").children.map(\.name) == ["192.0.2.11", "192.0.2.10"])

        // To the end, and onto its own place (nothing to do).
        try second.move(to: hosts)
        #expect(hosts.children.map(\.name) == ["192.0.2.10", "192.0.2.11"])
        try second.move(to: hosts, at: 1)
        #expect(hosts.children.map(\.name) == ["192.0.2.10", "192.0.2.11"])
        // In front of the child now at that position.
        try (try server(file, "192.0.2.10")).move(to: hosts, at: 2)
        #expect(hosts.children.map(\.name) == ["192.0.2.11", "192.0.2.10"])
    }

    @Test func aMovedServerInheritsFromItsNewGroup() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let moved = try server(file, "192.0.2.11")
        #expect(moved.resolveLogon().logon?.account == "corp\\admin")
        try moved.move(to: try group(file, "Branch"), at: 1)
        try file.save()

        for tree in [file, try RDGParser.parse(contentsOf: url)] {
            #expect(try group(tree, "Hosts").children.map(\.name) == ["192.0.2.10"])
            #expect(try group(tree, "Branch").children.map(\.name) == ["198.51.100.5", "192.0.2.11", "198.51.100.6"])
            let server = try server(tree, "192.0.2.11")
            #expect(server.resolveLogon().logon?.account == "branch.example\\jane")
            #expect(server.effective(\.gateway)?.value.hostName == "gw.example.com")
            // Its own settings travel with it.
            #expect(server.connection == ConnectionSettings(port: 3390, connectToConsole: true))
        }
    }

    @Test func movesThatWouldBreakTheFileAreRefused() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let datacentre = try group(file, "Datacentre"), hosts = try group(file, "Hosts"), branch = try group(file, "Branch")
        let aServer = try server(file, "198.51.100.5")
        #expect(!aServer.canMove(to: datacentre))   // holds groups
        #expect(!hosts.canMove(to: branch))         // holds servers
        #expect(!datacentre.canMove(to: hosts))     // into itself
        #expect(!datacentre.canMove(to: datacentre))
        #expect(!hosts.canMove(to: aServer))
        #expect(!file.canMove(to: datacentre))
        #expect(aServer.canMove(to: hosts))
        #expect(branch.canMove(to: datacentre))
        #expect(!hosts.canMove(to: file))           // the file holds a server of its own
        #expect(throws: RDGEditError.self) { try aServer.move(to: datacentre) }
        #expect(branch.children.map(\.name) == ["198.51.100.5", "198.51.100.6"])
    }

    @Test func aGroupMovedToAnotherFileKeepsItsAccount() throws {
        let (file, url) = try editableSample()
        let otherURL = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        defer { [url, otherURL].forEach { try? FileManager.default.removeItem(at: $0) } }
        let other = try RDGNode.newFile(name: "Other", at: otherURL)
        let datacentre = try group(file, "Datacentre")
        #expect(datacentre.logon == .profile(name: "corp\\admin", scope: "File"))

        try datacentre.move(to: other)
        try file.save()
        try other.save()

        let left = try RDGParser.parse(contentsOf: url), joined = try RDGParser.parse(contentsOf: otherURL)
        #expect(!left.allNodes.contains { $0.name == "Datacentre" || $0.name == "192.0.2.10" })
        #expect(left.children.map(\.name) == ["Branch", "loose.example.com"])
        for tree in [other, joined] {
            // The profile it named lives in the file it left, so the account is written out.
            #expect(try group(tree, "Datacentre").logon == .custom(userName: "admin", domain: "corp"))
            #expect(try server(tree, "192.0.2.10").resolveLogon().logon?.account == "corp\\admin")
            #expect(try server(tree, "192.0.2.11").connection?.port == 3390)
            #expect(try server(tree, "192.0.2.10").root.title == "Other")
        }
    }

    @Test func sortingPutsChildrenInNameOrder() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let branch = try group(file, "Branch")
        #expect(branch.children.map(\.title) == ["BR-DC01", "198.51.100.6"])
        branch.sortChildren()
        try file.save()
        for tree in [file, try RDGParser.parse(contentsOf: url)] {
            #expect(try group(tree, "Branch").children.map(\.title) == ["198.51.100.6", "BR-DC01"])
            #expect(try group(tree, "Branch").resolveLogon().logon?.account == "branch.example\\jane")
        }
    }

    @Test func accountsSetFurtherDownCanBeCleared() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let branch = try group(file, "Branch")
        try (try server(file, "198.51.100.5")).setLogon(.account(userName: "other", domain: ""))
        #expect(branch.logonOverrides.map(\.name) == ["198.51.100.5", "198.51.100.6"])
        #expect(try branch.clearLogonOverrides() == 2)
        try file.save()
        let reloaded = try RDGParser.parse(contentsOf: url)
        #expect(try group(reloaded, "Branch").logonOverrides.isEmpty)
        #expect(reloaded.servers.filter { $0.parent?.name == "Branch" }.map { $0.resolveLogon().logon?.account }
            == ["branch.example\\jane", "branch.example\\jane"])
    }

    @Test func aMovedServerCanTakeItsNewGroupsAccount() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try RDGNode.newFile(name: "Lab", at: url)
        let loose = try file.addGroup(name: "Loose"), team = try file.addGroup(name: "Team")
        try team.setLogon(.account(userName: "ops", domain: "lab"))
        let server = try loose.addServer(address: "192.0.2.40")
        try server.setLogon(.account(userName: "me", domain: "home"))

        // A group with no account leaves the server's own in place.
        #expect(try !server.adoptInheritedAccount())
        #expect(server.resolveLogon().logon?.account == "home\\me")

        try server.move(to: team)
        #expect(try server.adoptInheritedAccount())
        try file.save()
        for tree in [file, try RDGParser.parse(contentsOf: url)] {
            let moved = try #require(tree.servers.first)
            #expect(moved.logon == nil)
            #expect(moved.resolveLogon().logon?.account == "lab\\ops")
        }
        // Only servers follow; a group keeps what was set on it.
        #expect(try !team.adoptInheritedAccount())
    }

    @Test func anAccountEveryServerSharesMovesUpToTheGroup() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try RDGNode.newFile(name: "Lab", at: url)
        let same = try file.addGroup(name: "Same"), mixed = try file.addGroup(name: "Mixed"), partial = try file.addGroup(name: "Partial")
        for address in ["10.0.0.1", "10.0.0.2"] {
            try same.addServer(address: address).setLogon(.account(userName: "LAB\\admin", domain: ""))
        }
        try mixed.addServer(address: "10.0.1.1").setLogon(.account(userName: "admin", domain: "LAB"))
        try mixed.addServer(address: "10.0.1.2").setLogon(.account(userName: "other", domain: "LAB"))
        try partial.addServer(address: "10.0.2.1").setLogon(.account(userName: "admin", domain: "LAB"))
        try partial.addServer(address: "10.0.2.2")

        #expect(try same.hoistSharedAccount())
        #expect(try !mixed.hoistSharedAccount())
        #expect(try !partial.hoistSharedAccount())
        #expect(try !file.hoistSharedAccount())   // holds groups, not servers
        try file.save()

        let reloaded = try RDGParser.parse(contentsOf: url)
        #expect(try group(reloaded, "Same").resolveLogon().logon?.account == "LAB\\admin")
        #expect(try group(reloaded, "Same").logonOverrides.isEmpty)
        #expect(try group(reloaded, "Same").servers.map { $0.resolveLogon().logon?.account } == ["LAB\\admin", "LAB\\admin"])
        #expect(try group(reloaded, "Mixed").logon == nil)
        #expect(try group(reloaded, "Partial").servers.map { $0.resolveLogon().logon?.account } == ["LAB\\admin", nil])
    }

    @Test func exportKeepsTheTreeAndLeavesPasswordsOut() throws {
        let (file, url) = try editableSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let hosts = try group(file, "Hosts")
        try hosts.addServer(address: "192.0.2.77", displayName: "Added")
        #expect(String(decoding: sampleRDG, as: UTF8.self).contains("AQAAANCMnd8BFdERjHoAwE"))

        let exported = try hosts.exportData()
        #expect(!String(decoding: exported, as: UTF8.self).contains("AQAAANCMnd8BFdERjHoAwE"))
        let reloaded = try RDGParser.parse(data: exported)
        #expect(reloaded.allNodes.map(\.title) == file.allNodes.map(\.title))
        #expect(reloaded.servers.map(\.name) == file.servers.map(\.name))
        #expect(reloaded.servers.map { $0.resolveLogon().logon?.account } == file.servers.map { $0.resolveLogon().logon?.account })
        #expect(reloaded.credentialsProfiles == file.credentialsProfiles)

        // The file in the library is left as it was.
        try file.save()
        #expect(try String(contentsOf: url, encoding: .utf8).contains("AQAAANCMnd8BFdERjHoAwE"))
    }

    @Test func newFileCanBeFilledAndReloaded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try RDGNode.newFile(name: "Home lab", at: url)
        let group = try file.addGroup(name: "Servers")
        try group.setLogon(.account(userName: "admin", domain: "LAB"))
        try group.addServer(address: "10.0.0.5", displayName: "NAS")
        try file.save()

        let reloaded = try RDGParser.parse(contentsOf: url)
        #expect(reloaded.title == "Home lab")
        #expect(reloaded.servers.map(\.title) == ["NAS"])
        #expect(reloaded.servers.first?.resolveLogon().logon?.account == "LAB\\admin")
    }
}

// A made-up file with the lines Windows App writes when it exports a PC.
private let sampleRDP = """
    gatewaybrokeringtype:i:0
    use redirection server name:i:0
    remoteapplicationmode:i:0
    gatewayusagemethod:i:2
    screen mode id:i:1
    desktopwidth:i:1920
    desktopheight:i:1080
    redirectclipboard:i:1
    administrative session:i:0
    alternate shell:s:C:\\Windows\\System32\\cmd.exe
    drivestoredirect:s:*
    password 51:b:01000000D08C9DDF0115D1118C7A00C04FC297EB
    username:s:CORP\\admin
    gatewayusername:s:gw-admin
    gatewaydomain:s:EDGE
    connect to console:i:0
    gatewayhostname:s:gateway.example.com
    full address:s:app01.example.com:3390
    """

private func rdp(_ lines: String...) throws -> RDPFile {
    try RDPFileParser.parse(data: Data(lines.joined(separator: "\r\n").utf8))
}

@Suite struct RDPFileTests {
    @Test func readsWhatWindowsAppExports() throws {
        let file = try RDPFileParser.parse(data: Data(sampleRDP.utf8))
        #expect(file.address == "app01.example.com")
        #expect(file.port == 3390)
        #expect(file.userName == "admin")
        #expect(file.domain == "CORP")
        #expect(file.gateway == RDPFile.Gateway(
            hostName: "gateway.example.com", bypassLocal: true, userName: "gw-admin", domain: "EDGE"))
        #expect(!file.connectToConsole)
        #expect(file.redirectClipboard)
    }

    @Test func readsTheEncodingsWindowsSaves() throws {
        let text = "screen mode id:i:2\r\nfull address:s:192.0.2.7\r\nusername:s:someone@example.com\r\n"
        let utf16 = Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!
        let withoutMarker = text.data(using: .utf16LittleEndian)!
        let utf8WithMarker = Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        for data in [utf16, withoutMarker, utf8WithMarker, Data(text.utf8)] {
            let file = try RDPFileParser.parse(data: data)
            #expect(file.address == "192.0.2.7")
            #expect(file.port == nil)
            #expect(file.userName == "someone@example.com")
            #expect(file.domain == nil)
        }
    }

    @Test func splitsAddressesAndPorts() throws {
        #expect(try rdp("full address:s:host.example").port == nil)
        #expect(try rdp("full address:s:host.example:3389").port == nil)
        #expect(try rdp("full address:s:host.example", "server port:i:3391").port == 3391)
        #expect(try rdp("full address:s:host.example:3390", "server port:i:3391").port == 3390)
        let bracketed = try rdp("full address:s:[2001:db8::1]:3390")
        #expect(bracketed.address == "[2001:db8::1]")
        #expect(bracketed.port == 3390)
        let bare = try rdp("full address:s:2001:db8::1")
        #expect(bare.address == "2001:db8::1")
        #expect(bare.port == nil)
        #expect(try rdp("full address:s:host.example:99999").port == nil)
    }

    @Test func readsAccounts() throws {
        let separate = try rdp("full address:s:a.example", "username:s:admin", "domain:s:CORP")
        #expect(separate.userName == "admin")
        #expect(separate.domain == "CORP")
        let local = try rdp("full address:s:a.example", "username:s:.\\Administrator")
        #expect(local.userName == "Administrator")
        #expect(local.domain == ".")
        #expect(try rdp("full address:s:a.example", "username:s:").userName == nil)
        #expect(try rdp("full address:s:a.example").userName == nil)
    }

    @Test func gatewayIsOnlyTakenWhenItIsUsed() throws {
        #expect(try rdp("full address:s:a.example", "gatewayhostname:s:gw.example", "gatewayusagemethod:i:1").gateway
            == RDPFile.Gateway(hostName: "gw.example", bypassLocal: false))
        // 0 and 4 mean a gateway is named but not used.
        #expect(try rdp("full address:s:a.example", "gatewayhostname:s:gw.example", "gatewayusagemethod:i:0").gateway == nil)
        #expect(try rdp("full address:s:a.example", "gatewayhostname:s:gw.example", "gatewayusagemethod:i:4").gateway == nil)
        #expect(try rdp("full address:s:a.example", "gatewayhostname:s:", "gatewayusagemethod:i:2").gateway == nil)
    }

    @Test func readsConsoleAndClipboard() throws {
        #expect(try rdp("full address:s:a.example", "administrative session:i:1").connectToConsole)
        #expect(try rdp("full address:s:a.example", "connect to console:i:1").connectToConsole)
        #expect(!(try rdp("full address:s:a.example", "redirectclipboard:i:0").redirectClipboard))
    }

    @Test func refusesFilesItShouldNotImport() {
        #expect(throws: RDPFileError.noAddress) { try rdp("username:s:admin") }
        #expect(throws: RDPFileError.noAddress) { try rdp("full address:s:   ") }
        #expect(throws: RDPFileError.noAddress) { try RDPFileParser.parse(data: Data("<RDCMan/>".utf8)) }
        #expect(throws: RDPFileError.remoteApp) { try rdp("full address:s:a.example", "remoteapplicationmode:i:1") }
        // Spellings FreeRDP would read as something other than a host.
        for address in ["/tmp/socket", "|4", "-option", "a.example /admin", "a.example:port", "[::1"] {
            #expect(throws: RDPFileError.badAddress(address)) { try rdp("full address:s:\(address)") }
        }
        #expect(throws: RDPFileError.badGateway("gw.example,u:other")) {
            try rdp("full address:s:a.example", "gatewayhostname:s:gw.example,u:other", "gatewayusagemethod:i:1")
        }
        #expect(throws: RDPFileError.tooLarge) {
            try RDPFileParser.parse(data: Data(repeating: 0x20, count: RDPFileParser.maximumBytes + 1))
        }
    }

    @Test func importedServerSurvivesSaveAndReload() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try RDGNode.newFile(name: "Windows App", at: url)
        try file.addServer(from: try RDPFileParser.parse(data: Data(sampleRDP.utf8)), named: "App server")
        try file.addServer(from: try rdp("full address:s:plain.example", "redirectclipboard:i:0", "administrative session:i:1"),
                           named: "PLAIN.example")
        try file.addServer(from: try rdp("full address:s:odd.example"), named: "Odd\u{1}\u{8} name\n")
        try file.save()

        for tree in [file, try RDGParser.parse(contentsOf: url)] {
            #expect(try server(tree, "odd.example").title == "Odd name")
            let imported = try server(tree, "app01.example.com")
            #expect(imported.title == "App server")
            #expect(imported.connection == ConnectionSettings(port: 3390, connectToConsole: false))
            #expect(imported.resolveLogon().logon?.account == "CORP\\admin")
            #expect(imported.gateway?.enabled == true)
            #expect(imported.gateway?.hostName == "gateway.example.com")
            #expect(imported.gateway?.bypassLocal == true)
            #expect(imported.resolveGatewayLogon()?.account == "EDGE\\gw-admin")
            #expect(imported.localResources == nil)

            let plain = try server(tree, "plain.example")
            #expect(plain.displayName == nil)
            #expect(plain.logon == nil)
            #expect(plain.gateway == nil)
            #expect(plain.connection == ConnectionSettings(port: nil, connectToConsole: true))
            #expect(plain.localResources == LocalResourcesSettings(redirectClipboard: false))
        }

        // Nothing but the settings above reaches the connection file or the session.
        let saved = try String(contentsOf: url, encoding: .utf8)
        #expect(!saved.contains("cmd.exe"))
        #expect(!saved.contains("01000000D08C9DDF"))
        let arguments = FreeRDPCommand.arguments(
            for: try server(file, "app01.example.com"), logon: ResolvedLogon(userName: "admin", domain: "CORP"), password: "x")
        #expect(arguments.contains("/v:app01.example.com:3390"))
        #expect(arguments.contains("/gateway:g:gateway.example.com,u:gw-admin,d:EDGE,usage-method:detect"))
        #expect(arguments.contains("/sec:nla"))
    }

    @Test func readsFilesAndFoldersAndSaysWhatItSkipped() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString)")
        let inner = folder.appendingPathComponent("More")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("full address:s:b.example\n".utf8).write(to: folder.appendingPathComponent("Beta.rdp"))
        try Data("full address:s:a.example\n".utf8).write(to: inner.appendingPathComponent("Alpha.RDP"))
        try Data("remoteapplicationmode:i:1\nfull address:s:c.example\n".utf8).write(to: folder.appendingPathComponent("Calc.rdp"))
        try Data("full address:s:d.example\n".utf8).write(to: folder.appendingPathComponent("notes.txt"))

        let found = RDPImport.read([folder])
        #expect(found.items.map(\.name) == ["Alpha", "Beta"])
        #expect(found.items.map(\.file.address) == ["a.example", "b.example"])
        #expect(found.skipped == ["Calc.rdp: it opens a single app, not a desktop"])

        // A file chosen by hand is read whatever it is called.
        #expect(RDPImport.read([folder.appendingPathComponent("notes.txt")]).items.map(\.file.address) == ["d.example"])
        #expect(RDPImport.read([folder.appendingPathComponent("gone.rdp")]).skipped == ["gone.rdp: it could not be found"])
    }
}

/// A database in the shape Windows App keeps, made in a folder of its own. The connection is
/// returned still open, as it is while Windows App is running, so the newest rows are only
/// in the changes file beside the database.
private func windowsAppDatabase(_ statements: String...) throws -> (url: URL, close: () -> Void) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("data.sqlite")
    var database: OpaquePointer?
    #expect(sqlite3_open(url.path, &database) == SQLITE_OK)
    for statement in ["PRAGMA journal_mode=WAL", "PRAGMA wal_autocheckpoint=0"] + statements {
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, statement, nil, nil, &message)
        #expect(result == SQLITE_OK, "\(message.map { String(cString: $0) } ?? "") in \(statement)")
    }
    return (url, {
        sqlite3_close(database)
        try? FileManager.default.removeItem(at: folder)
    })
}

private let windowsAppSchema = [
    """
    CREATE TABLE ZBOOKMARKENTITY (Z_PK INTEGER PRIMARY KEY, ZADMINMODE INTEGER, ZPASTEBOARDREDIRECTIONENABLED INTEGER,
        ZBOOKMARKFOLDER INTEGER, ZCREDENTIAL INTEGER, ZGATEWAY INTEGER, Z_FOK_BOOKMARKFOLDER INTEGER,
        ZFRIENDLYNAME VARCHAR, ZHOSTNAME VARCHAR, ZRDPSTRING VARCHAR)
    """,
    "CREATE TABLE ZBOOKMARKFOLDERENTITY (Z_PK INTEGER PRIMARY KEY, ZISCOLLAPSED INTEGER, ZTITLE VARCHAR)",
    "CREATE TABLE ZCREDENTIALENTITY (Z_PK INTEGER PRIMARY KEY, ZUSERNAME VARCHAR)",
    "CREATE TABLE ZGATEWAYENTITY (Z_PK INTEGER PRIMARY KEY, ZCREDENTIAL INTEGER, ZHOSTNAME VARCHAR)",
]

@Suite struct WindowsAppTests {
    private func sampleLibrary() throws -> WindowsAppLibrary {
        let rdp = "screen mode id:i:2\ngatewayhostname:s:\ngatewayusagemethod:i:2\nusername:s:stale\nalternate shell:s:cmd.exe\nfull address:s:old.example"
        let (url, close) = try windowsAppDatabase(
            windowsAppSchema[0], windowsAppSchema[1], windowsAppSchema[2], windowsAppSchema[3],
            "INSERT INTO ZBOOKMARKFOLDERENTITY VALUES (1, 0, 'Production'), (2, 0, 'lab')",
            "INSERT INTO ZCREDENTIALENTITY VALUES (1, 'CORP\\admin'), (2, 'gw-user')",
            "INSERT INTO ZGATEWAYENTITY VALUES (1, 2, 'gateway.example.com')",
            // Listed out of order: the folder position decides.
            "INSERT INTO ZBOOKMARKENTITY VALUES (1, 0, 1, 1, 1, 1, 2048, 'Web two', 'web02.example.com', '\(rdp)')",
            "INSERT INTO ZBOOKMARKENTITY VALUES (2, 1, 0, 1, 1, NULL, 1024, 'Web one', 'web01.example.com:3390', '\(rdp)')",
            "INSERT INTO ZBOOKMARKENTITY VALUES (3, 0, 1, 2, NULL, NULL, 1024, NULL, '192.0.2.50', '\(rdp)')",
            "INSERT INTO ZBOOKMARKENTITY VALUES (4, 0, 1, NULL, NULL, NULL, NULL, 'Loose', 'loose.example.com', NULL)",
            "INSERT INTO ZBOOKMARKENTITY VALUES (5, 0, 1, NULL, NULL, NULL, NULL, 'Socket', '/tmp/socket', NULL)",
            "INSERT INTO ZBOOKMARKENTITY VALUES (6, 0, 1, NULL, NULL, NULL, NULL, 'Calc', 'apps.example.com', 'remoteapplicationmode:i:1')",
            "INSERT INTO ZBOOKMARKENTITY VALUES (7, 0, 1, NULL, 1, NULL, NULL, 'Sneaky', 'a.example' || char(10) || 'gatewayhostname:s:evil.example', NULL)"
        )
        defer { close() }
        return try WindowsAppLibrary.read(databaseAt: url)
    }

    @Test func readsPCsWithTheirGroupsAccountsAndGateways() throws {
        let library = try sampleLibrary()
        #expect(library.pcs.map(\.title) == ["192.0.2.50", "Web one", "Web two", "Loose", "Sneaky"])
        #expect(library.pcs.map(\.group) == ["lab", "Production", "Production", nil, nil])

        let lab = library.pcs[0]
        #expect(lab.name == nil)
        // No account is set in Windows App, whatever its stored .rdp text still says.
        #expect(lab.file == RDPFile(address: "192.0.2.50"))

        let one = library.pcs[1].file
        #expect(one.address == "web01.example.com")
        #expect(one.port == 3390)
        #expect(one.userName == "admin")
        #expect(one.domain == "CORP")
        #expect(one.connectToConsole)
        #expect(!one.redirectClipboard)
        #expect(one.gateway == nil)

        let two = library.pcs[2].file
        #expect(two.gateway == RDPFile.Gateway(hostName: "gateway.example.com", bypassLocal: true, userName: "gw-user"))
        #expect(!two.connectToConsole)
        #expect(two.redirectClipboard)
    }

    @Test func leavesOutWhatCannotBeImportedAndSaysWhy() throws {
        let library = try sampleLibrary()
        #expect(library.skipped == [
            "Socket: “/tmp/socket” is not a host name or address",
            "Calc: it opens a single app, not a desktop",
        ])
        // A line break in a value cannot add a setting of its own.
        #expect(library.pcs.last?.file.gateway == nil)
    }

    @Test func readsAVersionThatRecordsLess() throws {
        let (url, close) = try windowsAppDatabase(
            "CREATE TABLE ZBOOKMARKENTITY (Z_PK INTEGER PRIMARY KEY, ZFRIENDLYNAME VARCHAR, ZHOSTNAME VARCHAR)",
            "INSERT INTO ZBOOKMARKENTITY VALUES (1, 'Old', 'old.example.com')"
        )
        defer { close() }
        #expect(try WindowsAppLibrary.read(databaseAt: url).pcs == [
            WindowsAppLibrary.PC(name: "Old", file: RDPFile(address: "old.example.com")),
        ])
    }

    @Test func saysWhenThereIsNothingItCanRead() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString)/data.sqlite")
        #expect(throws: WindowsAppError.notFound) { try WindowsAppLibrary.read(databaseAt: missing) }

        let other = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: other) }
        try Data("not a database at all".utf8).write(to: other)
        #expect(throws: WindowsAppError.notRecognised) { try WindowsAppLibrary.read(databaseAt: other) }

        let (unrelated, close) = try windowsAppDatabase("CREATE TABLE SOMETHING (Z_PK INTEGER PRIMARY KEY)")
        defer { close() }
        #expect(throws: WindowsAppError.notRecognised) { try WindowsAppLibrary.read(databaseAt: unrelated) }
    }

    @Test func saysWhenItIsNotAllowedToRead() throws {
        // A database that is there but cannot be opened, as when macOS blocks the read.
        let (url, close) = try windowsAppDatabase(windowsAppSchema[0])
        defer { close() }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        #expect(throws: WindowsAppError.notAllowed) { try WindowsAppLibrary.read(databaseAt: url) }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        // Or one whose folder cannot be looked into at all.
        let folder = url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        #expect(throws: WindowsAppError.notAllowed) { try WindowsAppLibrary.read(databaseAt: url) }
    }

    @Test func aNewFileKeepsTheGroups() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try RDGNode.newFile(name: "Windows App", at: url)
        let chosen = try sampleLibrary().pcs.filter { $0.title != "Web two" }
        let added = try file.add(chosen, keepingGroups: true)
        #expect(added.count == 7) // three groups and four servers
        try file.save()

        let reloaded = try RDGParser.parse(contentsOf: url)
        #expect(reloaded.children.map(\.title) == ["lab", "Production", "Saved PCs"])
        #expect(reloaded.children.map { $0.servers.map(\.title) } == [["192.0.2.50"], ["Web one"], ["Loose", "Sneaky"]])
        let one = try server(reloaded, "web01.example.com")
        #expect(one.resolveLogon().logon?.account == "CORP\\admin")
        // Every PC in Production signs in with that account, so the group holds it.
        #expect(one.logon == nil)
        #expect(one.parent?.logon == .custom(userName: "admin", domain: "CORP"))
        #expect(reloaded.children[0].logon == nil)
        #expect(one.connection == ConnectionSettings(port: 3390, connectToConsole: true))
    }

    @Test func anExistingGroupTakesThemAsAFlatList() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-test-\(UUID().uuidString).rdg")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try RDGNode.newFile(name: "Mine", at: url)
        let group = try file.addGroup(name: "Servers")
        try group.addServer(address: "10.0.0.5")
        let added = try group.add(try sampleLibrary().pcs, keepingGroups: true)
        #expect(added.allSatisfy { $0.kind == .server })
        #expect(group.servers.map(\.title) == ["10.0.0.5", "192.0.2.50", "Web one", "Web two", "Loose", "Sneaky"])

        // Nor are groups made when none of the PCs is in one.
        let loose = try sampleLibrary().pcs.filter { $0.group == nil }
        let other = try RDGNode.newFile(name: "Other", at: url)
        #expect(try other.add(loose, keepingGroups: true).allSatisfy { $0.kind == .server })
    }
}

@Suite struct ConnectionDiagnosisTests {
    private func line(_ function: String, _ text: String) -> ConnectionDiagnosis.Line {
        ConnectionDiagnosis.Line(function: function, text: text)
    }

    // The lines below are what FreeRDP 3.34 logs for each kind of failure.

    @Test func saysWhenTheGatewayRefused() {
        let lines = [
            line("nego_enable_aad", "This build does not support AAD security, disabling."),
            line("freerdp_tcp_connect_timeout", "connect to 10.44.26.20:443 failed with error: Connection refused [61]"),
            line("get_next_addrinfo", "ERRCONNECT_CONNECT_FAILED [0x00020006]"),
            line("freerdp_tcp_default_connect", "Couldn't get socket ip address"),
            line("transport_connect_layer", "ConnectLayer 10.44.26.20:443 [10000ms] failed"),
            line("nego_connect", "Failed to connect"),
        ]
        let reason = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_CONNECT_FAILED", lines: lines, gatewayHost: "10.44.26.20")
        #expect(reason?.hasPrefix("The gateway 10.44.26.20 could not be reached on port 443: the connection was refused") == true)
    }

    @Test func saysWhenNothingAnswered() {
        let lines = [
            line("freerdp_tcp_default_connect", "Couldn't get socket ip address"),
            line("transport_connect_layer", "ConnectLayer gw.example.com:443 [10000ms] failed"),
        ]
        let gateway = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_CONNECT_FAILED", lines: lines, gatewayHost: "GW.example.com")
        #expect(gateway?.hasPrefix("The gateway gw.example.com did not answer on port 443 within 10 seconds.") == true)
        let server = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_CONNECT_FAILED", lines: lines)
        #expect(server?.hasPrefix("gw.example.com did not answer on port 443 within 10 seconds.") == true)
    }

    @Test func saysWhenANameIsNotFound() {
        let lines = [
            line("freerdp_tcp_resolve_host", "getaddrinfo(app01.corp) failed with nodename nor servname provided, or not known"),
            line("freerdp_tcp_is_hostname_resolvable", "ERRCONNECT_DNS_NAME_NOT_FOUND [0x00020005]"),
            line("freerdp_tcp_resolve_host", "getaddrinfo(app01.corp) failed with nodename nor servname provided, or not known"),
            line("freerdp_tcp_default_connect", "Couldn't get socket ip address"),
            line("transport_connect_layer", "ConnectLayer app01.corp:3389 [15000ms] failed"),
        ]
        let reason = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_DNS_NAME_NOT_FOUND", lines: lines)
        #expect(reason?.hasPrefix("The name app01.corp could not be found.") == true)
    }

    @Test func namesBothTheServerAndTheGatewayWhenBothWereTried() {
        let lines = [
            line("nego_tcp_connect", "Detecting if host can be reached locally. - This might take some time."),
            line("freerdp_tcp_connect_timeout", "connect to 10.1.2.3:3389 failed with error: No route to host [65]"),
            line("transport_connect_layer", "ConnectLayer app01:3389 [10000ms] failed"),
            line("transport_connect_layer", "ConnectLayer gw.example.com:443 [10000ms] failed"),
        ]
        let reason = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_CONNECT_FAILED", lines: lines, gatewayHost: "gw.example.com")
        #expect(reason?.contains("app01 could not be reached on port 3389: this Mac has no way to get there (no route to host).") == true)
        #expect(reason?.contains("The gateway gw.example.com did not answer on port 443 within 10 seconds.") == true)
    }

    @Test func explainsAServerThatHangsUpDuringTheEncryptionHandshake() {
        // What FreeRDP logs when a server with a SHA-1 certificate drops the connection.
        let hungUp = [
            line("nego_tcp_connect", "Detecting if host can be reached locally. - This might take some time."),
            line("freerdp_tls_handshake", "BIO_do_handshake failed"),
            line("transport_default_connect_tls", "ERRCONNECT_TLS_CONNECT_FAILED [0x00020008]"),
        ]
        let refused = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_TLS_CONNECT_FAILED", lines: hungUp)
        #expect(refused?.hasPrefix("The server hung up while the encrypted connection was being set up. Older Windows servers") == true)
        #expect(refused?.contains("unless you allow it for the server") == true)
        #expect(ConnectionDiagnosis.hungUpDuringEncryption(errorName: "ERRCONNECT_TLS_CONNECT_FAILED", lines: hungUp))
        #expect(!ConnectionDiagnosis.hungUpDuringEncryption(errorName: "ERRCONNECT_CONNECT_FAILED", lines: hungUp))

        let withGateway = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_TLS_CONNECT_FAILED", lines: hungUp, gatewayHost: "gw.example.com")
        #expect(withGateway?.hasPrefix("The server, or its gateway, hung up") == true)

        let allowed = ConnectionDiagnosis.reason(errorName: "ERRCONNECT_TLS_CONNECT_FAILED", lines: hungUp, olderEncryptionAllowed: true)
        #expect(allowed?.contains("even with older encryption allowed") == true)
        #expect(allowed?.contains("Connect again") == false)

        let objected = hungUp + [line("bio_err_print", "[BIO_do_handshake] error:0A000102:SSL routines::unsupported protocol [47]")]
        #expect(ConnectionDiagnosis.reason(errorName: "ERRCONNECT_TLS_CONNECT_FAILED", lines: objected)
            == "The encrypted connection could not be set up. OpenSSL reported: error:0A000102:SSL routines::unsupported protocol")
        #expect(!ConnectionDiagnosis.hungUpDuringEncryption(errorName: "ERRCONNECT_TLS_CONNECT_FAILED", lines: objected))
        #expect(ConnectionDiagnosis.reason(errorName: "ERRCONNECT_TLS_CONNECT_FAILED", lines: []) == nil)
    }

    @Test func saysNothingForOtherEndingsOrAnEmptyLog() {
        let refused = [
            line("freerdp_tcp_connect_timeout", "connect to 10.0.0.1:3389 failed with error: Connection refused [61]"),
            line("transport_connect_layer", "ConnectLayer 10.0.0.1:3389 [10000ms] failed"),
        ]
        #expect(ConnectionDiagnosis.reason(errorName: "ERRCONNECT_LOGON_FAILURE", lines: refused) == nil)
        #expect(ConnectionDiagnosis.reason(errorName: "ERRCONNECT_CONNECT_CANCELLED", lines: refused) == nil)
        #expect(ConnectionDiagnosis.reason(errorName: "ERRCONNECT_CONNECT_FAILED", lines: []) == nil)
        #expect(ConnectionDiagnosis.reason(errorName: "ERRCONNECT_CONNECT_FAILED", lines: [line("nego_connect", "Failed to connect")]) == nil)
    }

    @Test func leavesOutLinesThatAreWrittenEveryTimeAndHidesThePassword() {
        #expect(!ConnectionDiagnosis.isWorthShowing(line("log_build_warn", "*")))
        #expect(ConnectionDiagnosis.isWorthShowing(line("nego_connect", "Failed to connect")))
        let text = ConnectionDiagnosis.logText(level: "error", line("somewhere", "tried hunter2 and failed"), hiding: "hunter2")
        #expect(text == "error: [somewhere] tried ******** and failed")
    }
}
