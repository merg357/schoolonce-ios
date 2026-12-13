import UIKit
import Capacitor

/// Bridge view controller for SchoolOnce. Registers the app-local
/// SchoolOnceBridgePlugin plugin before the page loads.
class ViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(SchoolOnceBridgePlugin())
    }
}
