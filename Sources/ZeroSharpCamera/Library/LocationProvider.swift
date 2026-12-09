import CoreLocation
import Foundation

/// 拍摄地点（设置里打开“记录拍摄地点”才工作，默认关）。
/// 只在 App 前台使用定位（“使用 App 期间”权限），关掉开关立刻停止定位。
/// 只在主线程使用。
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var wanted = false
    private var latest: CLLocation?
    /// 权限被拒绝时通知界面
    var onDenied: (() -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 10
    }

    func setEnabled(_ on: Bool) {
        wanted = on
        if on {
            switch manager.authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .authorizedWhenInUse, .authorizedAlways:
                manager.startUpdatingLocation()
            default:
                onDenied?()
            }
        } else {
            manager.stopUpdatingLocation()
            latest = nil
        }
    }

    /// 按快门时用的位置：10 分钟以内、精度 1 公里以内的最新定位；没有就不写（不猜）
    var currentLocation: CLLocation? {
        guard wanted, let l = latest, l.horizontalAccuracy >= 0, l.horizontalAccuracy <= 1000,
              -l.timestamp.timeIntervalSinceNow < 600 else { return nil }
        return l
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard wanted else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        case .denied, .restricted:
            onDenied?()
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let l = locations.last { latest = l }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 暂时拿不到位置（室内等）：保留上一次的定位，按快门时按时间判断还能不能用
    }
}
