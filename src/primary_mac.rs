//! The MAC address this machine reports to the Olidesk address book.

use hbb_common::serde_json::{Map, Value};

// Keys in `PeerInfo.platform_additions`, `/api/clients/register` and the address book API.
const KEY_MAC: &str = "mac_address";
const KEY_IS_WIFI: &str = "mac_is_wifi";

#[derive(Debug, Clone, PartialEq)]
pub struct PrimaryMac {
    /// Upper case, colon separated.
    pub address: String,
    pub is_wifi: bool,
}

/// The MAC worth storing for Wake-on-LAN: a physical wired adapter with its link up, or failing
/// that a connected Wi-Fi adapter. Virtual, VPN, Bluetooth and mobile adapters never count.
pub fn get() -> Option<PrimaryMac> {
    pick(imp::candidates())
}

/// What to merge into a JSON object to report `get()`. Empty if there is nothing to report.
pub fn to_json() -> Map<String, Value> {
    let mut m = Map::new();
    if let Some(mac) = get() {
        m.insert(KEY_MAC.into(), mac.address.into());
        m.insert(KEY_IS_WIFI.into(), mac.is_wifi.into());
    }
    m
}

struct Candidate {
    mac: Vec<u8>,
    is_wifi: bool,
    // Lowest wins. Must not change between calls, or a machine with two wired adapters would
    // keep changing its address book entry.
    order: (u8, u64),
}

fn pick(mut candidates: Vec<Candidate>) -> Option<PrimaryMac> {
    candidates.retain(|c| c.mac.len() == 6 && c.mac.iter().any(|b| *b != 0));
    candidates.sort_by_key(|c| (c.is_wifi, c.order));
    candidates.first().map(|c| PrimaryMac {
        address: c
            .mac
            .iter()
            .map(|b| format!("{:02X}", b))
            .collect::<Vec<_>>()
            .join(":"),
        is_wifi: c.is_wifi,
    })
}

#[cfg(target_os = "windows")]
mod imp {
    use super::Candidate;
    use hbb_common::log;
    use windows::Win32::NetworkManagement::{
        IpHelper::{FreeMibTable, GetIfTable2, MIB_IF_ROW2, MIB_IF_TABLE2},
        Ndis::{
            IfOperStatusUp, NdisPhysicalMedium802_3, NdisPhysicalMediumNative802_11,
            NdisPhysicalMediumUnspecified,
        },
    };
    use winreg::{enums::HKEY_LOCAL_MACHINE, RegKey};

    const IF_TYPE_ETHERNET_CSMACD: u32 = 6;
    const IF_TYPE_IEEE80211: u32 = 71;
    const NETWORK_CLASS: &str =
        "SYSTEM\\CurrentControlSet\\Control\\Network\\{4D36E972-E325-11CE-BFC1-08002BE10318}";

    pub fn candidates() -> Vec<Candidate> {
        let mut res = Vec::new();
        let mut table: *mut MIB_IF_TABLE2 = std::ptr::null_mut();
        unsafe {
            let err = GetIfTable2(&mut table);
            if err.is_err() || table.is_null() {
                log::error!("GetIfTable2 failed: {:?}", err);
                return res;
            }
            let rows = std::slice::from_raw_parts(
                std::ptr::addr_of!((*table).Table) as *const MIB_IF_ROW2,
                (*table).NumEntries as usize,
            );
            res.extend(rows.iter().filter_map(candidate));
            FreeMibTable(table as _);
        }
        res
    }

    fn candidate(row: &MIB_IF_ROW2) -> Option<Candidate> {
        // Bit 0 is HardwareInterface.
        if row.OperStatus != IfOperStatusUp || row.InterfaceAndOperStatusFlags._bitfield & 1 == 0 {
            return None;
        }
        let bus = bus(row)?;
        let medium = row.PhysicalMediumType;
        let is_wifi = row.Type == IF_TYPE_IEEE80211 || medium == NdisPhysicalMediumNative802_11;
        if !is_wifi {
            // A phone sharing its connection over USB also looks like Ethernet, but does not
            // claim to be 802.3.
            let is_wired = row.Type == IF_TYPE_ETHERNET_CSMACD
                && (medium == NdisPhysicalMedium802_3
                    || (medium == NdisPhysicalMediumUnspecified && bus != "USB"));
            if !is_wired {
                return None;
            }
        }
        // Windows can randomize the current Wi-Fi address, so use the one in the hardware.
        let address = if is_wifi && row.PermanentPhysicalAddress.iter().any(|b| *b != 0) {
            &row.PermanentPhysicalAddress
        } else {
            &row.PhysicalAddress
        };
        let len = (row.PhysicalAddressLength as usize).min(address.len());
        Some(Candidate {
            mac: address[..len].to_vec(),
            is_wifi,
            // Built-in adapters before docks and dongles.
            order: ((bus == "USB") as u8, unsafe { row.InterfaceLuid.Value }),
        })
    }

    /// The bus the adapter sits on, `None` for software adapters. The flags in the row are not
    /// enough: drivers like Npcap's loopback adapter claim to be hardware.
    fn bus(row: &MIB_IF_ROW2) -> Option<String> {
        let id: String = RegKey::predef(HKEY_LOCAL_MACHINE)
            .open_subkey(format!(
                "{}\\{{{:?}}}\\Connection",
                NETWORK_CLASS, row.InterfaceGuid
            ))
            .ok()?
            .get_value("PnPInstanceId")
            .ok()?;
        let bus = id.split('\\').next()?.to_uppercase();
        // "{" is a software bus such as the one of the Wi-Fi Direct virtual adapters.
        let is_software = matches!(bus.as_str(), "" | "ROOT" | "SWD" | "SW")
            || bus.starts_with("BTH")
            || bus.starts_with('{');
        (!is_software).then_some(bus)
    }
}

#[cfg(target_os = "linux")]
mod imp {
    use super::Candidate;
    use std::{fs, path::Path};

    pub fn candidates() -> Vec<Candidate> {
        fs::read_dir("/sys/class/net")
            .map(|dir| {
                dir.flatten()
                    .filter_map(|entry| candidate(&entry.path()))
                    .collect()
            })
            .unwrap_or_default()
    }

    fn candidate(path: &Path) -> Option<Candidate> {
        let read = |name: &str| {
            fs::read_to_string(path.join(name))
                .map(|s| s.trim().to_owned())
                .ok()
        };
        // Only adapters backed by a device have this link: no bridges, VPNs or containers.
        let device = fs::canonicalize(path.join("device")).ok()?;
        // 1 is ARPHRD_ETHER.
        if read("type")? != "1" || read("operstate")? != "up" {
            return None;
        }
        let is_wifi = path.join("phy80211").exists() || path.join("wireless").exists();
        // Plain Ethernet has no DEVTYPE, Bluetooth and mobile broadband do.
        if !is_wifi && read("uevent")?.contains("DEVTYPE=") {
            return None;
        }
        let mac = read("address")?
            .split(':')
            .map(|b| u8::from_str_radix(b, 16))
            .collect::<Result<Vec<_>, _>>()
            .ok()?;
        Some(Candidate {
            mac,
            is_wifi,
            // Built-in adapters before docks and dongles.
            order: (
                device.to_string_lossy().contains("/usb") as u8,
                read("ifindex")?.parse().ok()?,
            ),
        })
    }
}

#[cfg(not(any(target_os = "windows", target_os = "linux")))]
mod imp {
    pub fn candidates() -> Vec<super::Candidate> {
        Vec::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidate(last: u8, is_wifi: bool, order: (u8, u64)) -> Candidate {
        Candidate {
            mac: vec![0, 0x1a, 0x2b, 0x3c, 0x4d, last],
            is_wifi,
            order,
        }
    }

    #[test]
    fn test_pick_prefers_wired() {
        let mac = pick(vec![
            candidate(1, true, (0, 1)),
            candidate(2, false, (1, 2)),
            candidate(3, false, (0, 9)),
            candidate(4, false, (0, 5)),
        ]);
        assert_eq!(
            mac,
            Some(PrimaryMac {
                address: "00:1A:2B:3C:4D:04".to_owned(),
                is_wifi: false
            })
        );
    }

    #[test]
    fn test_pick_falls_back_to_wifi() {
        let mac = pick(vec![candidate(1, true, (0, 1))]);
        assert_eq!(mac.map(|m| m.is_wifi), Some(true));
    }

    #[test]
    fn test_pick_ignores_unusable_addresses() {
        let mut zero = candidate(0, false, (0, 1));
        zero.mac = vec![0; 6];
        let mut short = candidate(0, false, (0, 2));
        short.mac = Vec::new();
        assert_eq!(pick(vec![zero, short]), None);
    }
}
