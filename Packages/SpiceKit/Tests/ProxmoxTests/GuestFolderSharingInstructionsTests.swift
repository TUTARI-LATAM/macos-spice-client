import Testing
@testable import Proxmox

@Suite("Guest OS family classification")
struct GuestOSFamilyClassificationTests {
    @Test func debianFamily() {
        #expect(ProxmoxGuestOSFamily.classify(id: "ubuntu", name: "Ubuntu",
                                              prettyName: "Ubuntu 24.04.1 LTS") == .debian)
        #expect(ProxmoxGuestOSFamily.classify(id: "debian", name: "Debian GNU/Linux",
                                              prettyName: "Debian GNU/Linux 12 (bookworm)") == .debian)
        #expect(ProxmoxGuestOSFamily.classify(id: "kali", name: "Kali GNU/Linux",
                                              prettyName: "Kali GNU/Linux Rolling") == .debian)
        #expect(ProxmoxGuestOSFamily.classify(id: "linuxmint", name: "Linux Mint",
                                              prettyName: "Linux Mint 22") == .debian)
    }

    @Test func rhelFamily() {
        #expect(ProxmoxGuestOSFamily.classify(id: "rhel", name: "Red Hat Enterprise Linux",
                                              prettyName: "Red Hat Enterprise Linux 9.4") == .rhel)
        #expect(ProxmoxGuestOSFamily.classify(id: "centos", name: "CentOS Stream",
                                              prettyName: "CentOS Stream 9") == .rhel)
        #expect(ProxmoxGuestOSFamily.classify(id: "fedora", name: "Fedora Linux",
                                              prettyName: "Fedora Linux 40") == .rhel)
        #expect(ProxmoxGuestOSFamily.classify(id: "rocky", name: "Rocky Linux",
                                              prettyName: "Rocky Linux 9.4") == .rhel)
        #expect(ProxmoxGuestOSFamily.classify(id: "almalinux", name: "AlmaLinux",
                                              prettyName: "AlmaLinux 9.4") == .rhel)
    }

    @Test func suseArchWindowsAndUnknown() {
        #expect(ProxmoxGuestOSFamily.classify(id: "opensuse-leap", name: "openSUSE Leap",
                                              prettyName: "openSUSE Leap 15.6") == .suse)
        #expect(ProxmoxGuestOSFamily.classify(id: "sles", name: "SLES",
                                              prettyName: "SUSE Linux Enterprise Server 15") == .suse)
        #expect(ProxmoxGuestOSFamily.classify(id: "arch", name: "Arch Linux", prettyName: "Arch Linux") == .arch)
        #expect(ProxmoxGuestOSFamily.classify(id: "mswindows", name: "Microsoft Windows",
                                              prettyName: "Microsoft Windows Server 2022 Standard") == .windows)
        #expect(ProxmoxGuestOSFamily.classify(id: "windows", name: nil, prettyName: nil) == .windows)
        #expect(ProxmoxGuestOSFamily.classify(id: "freebsd", name: "FreeBSD", prettyName: "FreeBSD 14") == .unknown)
        #expect(ProxmoxGuestOSFamily.classify(id: nil, name: nil, prettyName: nil) == .unknown)
    }

    @Test func osInfoJSONMappingRequiresAtLeastOneDocumentedField() {
        let mapping = ProxmoxGuestAgentOSInfo(json: [
            "result": ["id": "ubuntu", "pretty-name": "Ubuntu 24.04 LTS", "version": "24.04"],
        ])
        #expect(mapping?.id == "ubuntu")
        #expect(mapping?.prettyName == "Ubuntu 24.04 LTS")
        #expect(mapping?.family == .debian)
        #expect(ProxmoxGuestAgentOSInfo(json: [:]) == nil)
        #expect(ProxmoxGuestAgentOSInfo(json: ["result": [:]]) == nil)
    }
}

@Suite("Guest folder-sharing instructions")
struct GuestFolderSharingInstructionsTests {
    private func ubuntu() -> ProxmoxGuestAgentOSInfo {
        ProxmoxGuestAgentOSInfo(id: "ubuntu", name: "Ubuntu", prettyName: "Ubuntu 24.04.1 LTS",
                                version: "24.04.1 LTS", kernelRelease: "6.8.0-45-generic",
                                machine: "x86_64")
    }

    @Test func debianKaliUbuntuUseApt() throws {
        let instructions = GuestFolderSharingInstructions(osInfo: ubuntu())
        #expect(instructions.family == .debian)
        #expect(instructions.detectedOSName == "Ubuntu 24.04.1 LTS")
        #expect(instructions.isDetectedByGuestAgent)
        #expect(!instructions.requiresGuestAgent)
        #expect(instructions.mountURL == "dav://localhost:9843")

        let texts = instructions.commands.map(\.text)
        #expect(texts.contains("sudo apt update"))
        #expect(texts.contains("sudo apt install -y spice-webdavd"))
        #expect(texts.contains("sudo systemctl enable --now spice-webdavd"))
        #expect(texts.contains("gio mount dav://localhost:9843"))
        #expect(texts.contains("sudo mount -t davfs http://localhost:9843 /mnt/spice-share"))
        #expect(instructions.copyText.contains("sudo apt install -y spice-webdavd"))
        #expect(instructions.copyText.contains("dav://localhost:9843"))
        #expect(!instructions.manualOnlyNotes.isEmpty)
    }

    @Test func rhelFamilyUsesDNFAndNotesPackageAvailability() {
        let info = ProxmoxGuestAgentOSInfo(id: "rocky", name: "Rocky Linux",
                                           prettyName: "Rocky Linux 9.4")
        let instructions = GuestFolderSharingInstructions(osInfo: info)
        #expect(instructions.family == .rhel)
        let texts = instructions.commands.map(\.text)
        #expect(texts.contains("sudo dnf install -y spice-webdavd"))
        #expect(texts.contains("sudo systemctl enable --now spice-webdavd"))
        #expect(texts.contains("gio mount dav://localhost:9843"))
        #expect(instructions.copyText.contains("sudo dnf install -y spice-webdavd"))
        #expect(instructions.manualOnlyNotes.contains { $0.contains("availability varies") })
        #expect(instructions.manualOnlyNotes.contains { $0.contains("repository") })
    }

    @Test func suseUsesZypper() {
        let info = ProxmoxGuestAgentOSInfo(id: "opensuse-leap", prettyName: "openSUSE Leap 15.6")
        let instructions = GuestFolderSharingInstructions(osInfo: info)
        #expect(instructions.family == .suse)
        #expect(instructions.commands.map(\.text).contains("sudo zypper install -y spice-webdavd"))
        #expect(instructions.copyText.contains("sudo zypper install -y spice-webdavd"))
    }

    @Test func archUsesPacman() {
        let info = ProxmoxGuestAgentOSInfo(id: "arch", prettyName: "Arch Linux")
        let instructions = GuestFolderSharingInstructions(osInfo: info)
        #expect(instructions.family == .arch)
        #expect(instructions.commands.map(\.text).contains("sudo pacman -S --needed spice-webdavd"))
    }

    @Test func windowsIsReadOnlyGuidanceOnly() {
        let info = ProxmoxGuestAgentOSInfo(id: "mswindows", name: "Microsoft Windows",
                                           prettyName: "Microsoft Windows Server 2022 Standard")
        let instructions = GuestFolderSharingInstructions(osInfo: info)
        #expect(instructions.family == .windows)
        #expect(instructions.mountURL == #"\\localhost@9843\DavWWWRoot"#)
        let texts = instructions.commands.map(\.text)
        #expect(texts.contains("Get-Service WebClient"))
        #expect(texts.contains("Set-Service -Name WebClient -StartupType Manual"))
        #expect(texts.contains("Start-Service WebClient"))
        #expect(texts.contains(#"net use Z: \\localhost@9843\DavWWWRoot"#))

        let notes = instructions.manualOnlyNotes.joined(separator: " ").lowercased()
        #expect(notes.contains("lock"))
        #expect(notes.contains("not claimed") || notes.contains("not supported"))
        #expect(notes.contains("read-only"))
        #expect(!instructions.requiresGuestAgent)
    }

    @Test func windowsWithoutAgentAddsVirtioWinManualSteps() {
        let instructions = GuestFolderSharingInstructions(osInfo: nil, guestOS: .windows)
        #expect(instructions.family == .windows)
        #expect(instructions.requiresGuestAgent)
        #expect(!instructions.isDetectedByGuestAgent)
        #expect(instructions.detectedOSName.contains("Windows"))
        #expect(instructions.detectedOSName.contains("guest agent unavailable"))
        let notes = instructions.manualOnlyNotes.joined(separator: " ")
        #expect(notes.contains("virtio-win"))
        #expect(notes.contains("qemu-ga") || notes.contains("virtio-win-guest-tools"))
    }

    @Test func unknownGuestWithoutAgentGetsGenericLinuxAndAgentSetup() {
        let instructions = GuestFolderSharingInstructions(osInfo: nil, guestOS: .linux)
        #expect(instructions.family == .unknown)
        #expect(instructions.requiresGuestAgent)
        #expect(instructions.detectedOSName.contains("Unknown"))
        #expect(instructions.mountURL == "dav://localhost:9843")
        let texts = instructions.commands.map(\.text)
        #expect(texts.contains { $0.contains("qemu-guest-agent") })
        #expect(texts.contains { $0.contains("spice-webdavd") })
        #expect(texts.contains("sudo systemctl enable --now spice-webdavd"))
        #expect(instructions.copyText.contains("qemu-guest-agent"))
        #expect(instructions.manualOnlyNotes.contains { $0.contains("could not be detected") })
    }

    @Test func copyTextContainsCommandsMountURLAndManualNotes() {
        let instructions = GuestFolderSharingInstructions(osInfo: ubuntu())
        let copy = instructions.copyText
        for command in instructions.commands {
            #expect(copy.contains(command.text))
        }
        #expect(copy.contains(instructions.mountURL))
        #expect(copy.contains("What still needs manual action"))
        for note in instructions.manualOnlyNotes {
            #expect(copy.contains(note))
        }
    }
}
