/// Xterm's mutually exclusive pointer reporting modes. Encoding is negotiated separately.
public enum MouseTrackingMode: Int {
    case disabled = 0
    case normal = 1000
    case buttonMotion = 1002
    case anyMotion = 1003
}
