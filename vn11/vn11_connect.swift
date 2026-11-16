import Foundation
import IOBluetooth

let defaultAddress = "EB-80-03-50-44-60"
let address = CommandLine.arguments.dropFirst().first ?? defaultAddress

guard let device = IOBluetoothDevice(addressString: address) else {
    fputs("VN11 Bluetooth device not found for address \(address)\n", stderr)
    exit(2)
}

let displayName = device.name?.isEmpty == false ? device.name! : "VN11"
print("VN11 Bluetooth device: \(displayName) \(address)")

if !device.isConnected() {
    let result = device.openConnection()
    print("openConnection result=\(result)")
}

print(device.isConnected() ? "connected" : "not connected")
exit(device.isConnected() ? 0 : 1)
