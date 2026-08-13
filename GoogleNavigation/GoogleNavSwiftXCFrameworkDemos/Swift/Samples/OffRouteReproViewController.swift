/// Repro for a Nav SDK 10.14.0 regression:
///
///   When guidance starts from a location that is NOT on the route's starting
///   point (e.g. a parking lot ~30m off any road segment), the road-snapped
///   location provider keeps emitting the SAME snapped coordinate (route
///   start) while the raw simulated location visibly walks away from it. On
///   10.10.0 the arrow tracked the raw location and a dotted lead-in line
///   was drawn from real location to route start.
///
/// How to read the console output (filter by `[GNAV-REPRO]`):
///   - `simLocation`   : the raw location we push into the simulator
///   - `RoadSnapped`   : what `GMSRoadSnappedLocationProvider` emits
///   - `navState`      : `GMSNavigationNavInfo.navState` at each nav-info tick
///
/// Expected: `RoadSnapped` follows `simLocation` (or navState → .rerouting
/// while off-route). Actual on 10.14.0: `RoadSnapped` stays pinned to route
/// start; navState stays `.enroute`.

import CoreLocation
import GoogleNavigation
import UIKit

class OffRouteReproViewController: UIViewController {

  private enum Repro {
    // "Parking lot" spot — ~40m off the nearest road used by the route.
    // Adjust to your own reproducible parking lot if needed.
    static let parkingLotStart = CLLocationCoordinate2D(latitude: 40.741100, longitude: -74.005400)

    // Destination — anywhere far enough that the router picks a normal road route.
    static let destination = CLLocationCoordinate2D(latitude: 40.758896, longitude: -73.985130)

    // ~1 step every 2s, ~7m per step, heading roughly east toward a real road.
    static let stepInterval: TimeInterval = 2.0
    static let stepLatDelta: CLLocationDegrees = 0.00002
    static let stepLonDelta: CLLocationDegrees = 0.00006
    static let stepCount: Int = 30
  }

  private lazy var mapView: GMSMapView = {
    let m = GMSMapView()
    m.isNavigationEnabled = true
    m.cameraMode = .following
    m.translatesAutoresizingMaskIntoConstraints = false
    return m
  }()

  private lazy var statusLabel: UILabel = {
    let l = UILabel()
    l.numberOfLines = 0
    l.textAlignment = .center
    l.backgroundColor = .systemYellow.withAlphaComponent(0.85)
    l.font = .systemFont(ofSize: 12)
    l.text = "Setting destination…"
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
  }()

  private var stepTimer: Timer?
  private var currentSimLocation = Repro.parkingLotStart
  private var stepIndex = 0

  override func viewDidLoad() {
    super.viewDidLoad()

    view.backgroundColor = .black
    view.addSubview(mapView)
    view.addSubview(statusLabel)
    NSLayoutConstraint.activate([
      mapView.topAnchor.constraint(equalTo: view.topAnchor),
      mapView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      mapView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      mapView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      statusLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 60),
    ])

    // Attach listeners BEFORE guidance starts so we catch the first ticks.
    mapView.navigator?.add(self)
    mapView.roadSnappedLocationProvider?.add(self)
    mapView.roadSnappedLocationProvider?.startUpdatingLocation()

    // Push initial off-route position.
    log("simLocation seed = \(Repro.parkingLotStart.latitude), \(Repro.parkingLotStart.longitude)")
    mapView.locationSimulator?.simulateLocation(at: Repro.parkingLotStart)

    // Set destination and start guidance.
    let waypoint = GMSNavigationWaypoint(location: Repro.destination, title: "Repro Destination")!
    mapView.navigator?.setDestinations([waypoint]) { [weak self] status in
      guard let self else { return }
      self.log("setDestinations status = \(status.rawValue)")
      guard status == .OK else {
        self.statusLabel.text = "setDestinations failed: \(status.rawValue)"
        return
      }
      self.mapView.navigator?.isGuidanceActive = true
      self.statusLabel.text =
        "Guidance active. Walking simulated location off-route for \(Repro.stepCount) steps.\nWatch `[GNAV-REPRO]` in console."
      self.startWalkingSimulatedLocation()
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    stepTimer?.invalidate()
    stepTimer = nil
    mapView.navigator?.remove(self)
    mapView.roadSnappedLocationProvider?.remove(self)
    mapView.roadSnappedLocationProvider?.stopUpdatingLocation()
    mapView.navigator?.isGuidanceActive = false
    mapView.navigator?.clearDestinations()
  }

  private func startWalkingSimulatedLocation() {
    stepTimer = Timer.scheduledTimer(withTimeInterval: Repro.stepInterval, repeats: true) {
      [weak self] timer in
      guard let self else { return }
      if self.stepIndex >= Repro.stepCount {
        timer.invalidate()
        self.log("walk finished after \(self.stepIndex) steps")
        return
      }
      self.stepIndex += 1
      self.currentSimLocation = CLLocationCoordinate2D(
        latitude: self.currentSimLocation.latitude + Repro.stepLatDelta,
        longitude: self.currentSimLocation.longitude + Repro.stepLonDelta
      )
      self.log(
        "step \(self.stepIndex) simLocation = \(self.currentSimLocation.latitude), \(self.currentSimLocation.longitude)"
      )
      self.mapView.locationSimulator?.simulateLocation(at: self.currentSimLocation)
    }
  }

  private func log(_ message: String) {
    print("[GNAV-REPRO] \(message)")
  }
}

// MARK: - GMSNavigatorListener

extension OffRouteReproViewController: GMSNavigatorListener {

  func navigator(_ navigator: GMSNavigator, didUpdate navInfo: GMSNavigationNavInfo) {
    let state: String =
      switch navInfo.navState {
      case .unknown: "unknown"
      case .enroute: "enroute"
      case .rerouting: "rerouting"
      case .stopped: "stopped"
      @unknown default: "unknown"
      }
    print(
      "[GNAV-REPRO] navState=\(state) routeChanged=\(navInfo.routeChanged)"
        + " distToStepM=\(navInfo.distanceToCurrentStepMeters)"
        + " distToDestM=\(navInfo.distanceToFinalDestinationMeters)"
    )
  }
}

// MARK: - GMSRoadSnappedLocationProviderListener

extension OffRouteReproViewController: GMSRoadSnappedLocationProviderListener {

  func locationProvider(_ provider: GMSRoadSnappedLocationProvider, didUpdate location: CLLocation)
  {
    print(
      "[GNAV-REPRO] RoadSnapped lat=\(location.coordinate.latitude)"
        + " lon=\(location.coordinate.longitude) speed=\(location.speed)"
        + " course=\(location.course) hAcc=\(location.horizontalAccuracy)"
    )
  }
}
