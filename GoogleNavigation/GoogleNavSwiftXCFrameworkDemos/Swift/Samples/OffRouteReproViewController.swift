/// Repro for a Nav SDK 10.14.0 regression:
///
///   Trip starts while the user is inside a parking lot whose exit is >30m
///   from the nearest road segment used by the route. The user drives AROUND
///   the parking lot (never yet reaching the road). On 10.14.0 the arrow on
///   the map is rendered snapped to the route's start point and stays there
///   — it doesn't reflect the actual GPS position — until the user physically
///   reaches the route start. On 10.10.0 the arrow tracked the raw location
///   and a dotted lead-in line was drawn from real position to route start.
///
/// How to read the console output (filter by `[GNAV-REPRO]`):
///   - `simLocation`   : the raw location we push into the simulator (car
///                       looping inside the parking lot, ~10m radius)
///   - `RoadSnapped`   : what `GMSRoadSnappedLocationProvider` emits
///   - `navState`      : `GMSNavigationNavInfo.navState` at each nav-info tick
///
/// Expected: `RoadSnapped` follows the parking-lot loop closely, and navState
/// eventually flips to `.rerouting` because the user is not on the route.
/// Actual on 10.14.0: `RoadSnapped` stays pinned to route start; navState
/// stays `.enroute`.

import CarPlay
import CoreLocation
import GoogleNavigation
import UIKit

class OffRouteReproViewController: UIViewController {

  private enum Repro {
    // Parking lot next to Infinum Varaždin (Međimurska ulica 28, 42000 Varaždin).
    // Exit is >30m from the nearest routable road segment.
    static let parkingLotCenter = CLLocationCoordinate2D(
      latitude: 46.31402721052344, longitude: 16.35265370011188)

    // Destination — Varaždin city centre, ~1km away. Any nearby destination works;
    // the bug is about the start position being off-road, not the destination.
    static let destination = CLLocationCoordinate2D(latitude: 46.3053, longitude: 16.3383)

    // Car loops around inside the parking lot. Never reaches the road.
    static let stepInterval: TimeInterval = 1.0
    static let stepCount: Int = 60  // 60s of driving around inside the lot
    static let radiusMeters: Double = 10  // ~10m loop radius
    static let stepsPerLap: Int = 12  // full lap every 12 steps
  }

  private lazy var mapView: GMSMapView = {
    // Fixed camera centred on the parking lot at zoom 18 so both the lot AND
    // the road exit are visible in one frame — needed to see whether the
    // dotted lead-in line is drawn.
    let camera = GMSCameraPosition(target: Repro.parkingLotCenter, zoom: 17)
    let m = GMSMapView(
      options: {
        let opts = GMSMapViewOptions()
        opts.camera = camera
        return opts
      }())
    m.isNavigationEnabled = true
    m.cameraMode = .free
    m.translatesAutoresizingMaskIntoConstraints = false

    // Hide Nav SDK's own turn header + ETA/back footer so the map area
    // (where the arrow + dotted lead-in line render) is unobstructed on CarPlay.
    m.settings.isNavigationHeaderEnabled = false
    m.settings.isNavigationFooterEnabled = false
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
    // Hidden on CarPlay so it doesn't overlap CPMapTemplate's turn / ETA cards.
    l.isHidden =
      ProcessInfo.processInfo.arguments.contains("-CPTemplateApplicationScene")
      || UIApplication.shared.connectedScenes.contains(where: { $0 is CPTemplateApplicationScene })
    return l
  }()

  private var stepTimer: Timer?
  private var currentSimLocation = Repro.parkingLotCenter
  private var stepIndex = 0
  private var hasStartedRepro = false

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
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // On CarPlay, mapView.navigator / locationSimulator aren't wired up until the
    // view is attached to the CPWindow — viewDidLoad is too early. Guard so this
    // fires exactly once.
    guard !hasStartedRepro else { return }
    hasStartedRepro = true
    startRepro()
  }

  private func startRepro() {
    log("startRepro — navigator=\(mapView.navigator != nil ? "ready" : "nil")")

    // Attach listeners BEFORE guidance starts so we catch the first ticks.
    mapView.navigator?.add(self)
    mapView.roadSnappedLocationProvider?.add(self)
    mapView.roadSnappedLocationProvider?.startUpdatingLocation()

    // Seed the simulator inside the parking lot BEFORE requesting the route,
    // so the router plans FROM here.
    log(
      "simLocation seed (parking lot centre) = \(Repro.parkingLotCenter.latitude), \(Repro.parkingLotCenter.longitude)"
    )
    mapView.locationSimulator?.simulateLocation(at: Repro.parkingLotCenter)

    // Set destination and start guidance.
    let waypoint = GMSNavigationWaypoint(location: Repro.destination, title: "Repro Destination")!
    mapView.navigator?.setDestinations([waypoint]) { [weak self] status in
      guard let self else { return }
      self.log("setDestinations status = \(status)")
      guard status == .OK else {
        self.statusLabel.text = "setDestinations failed: \(status)"
        return
      }
      self.mapView.navigator?.isGuidanceActive = true
      self.statusLabel.text =
        "Guidance active. Driving in a ~\(Int(Repro.radiusMeters))m loop inside the parking lot for \(Repro.stepCount) steps.\nWatch `[GNAV-REPRO]` in console."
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
        self.log("loop finished after \(self.stepIndex) steps — user never left the parking lot")
        return
      }
      self.stepIndex += 1
      self.currentSimLocation = self.loopCoordinate(forStep: self.stepIndex)
      self.log(
        "step \(self.stepIndex) simLocation = \(self.currentSimLocation.latitude), \(self.currentSimLocation.longitude)"
      )
      self.mapView.locationSimulator?.simulateLocation(at: self.currentSimLocation)
    }
  }

  /// Circle around the parking-lot centre at ~`radiusMeters` — every
  /// `stepsPerLap` steps completes one full lap. Ensures the sim location
  /// keeps changing but never leaves the lot.
  private func loopCoordinate(forStep step: Int) -> CLLocationCoordinate2D {
    let angle = Double(step) * (2.0 * .pi / Double(Repro.stepsPerLap))
    let metersPerDegLat = 111_000.0
    let metersPerDegLon = 111_000.0 * cos(Repro.parkingLotCenter.latitude * .pi / 180.0)
    let latOffset = sin(angle) * (Repro.radiusMeters / metersPerDegLat)
    let lonOffset = cos(angle) * (Repro.radiusMeters / metersPerDegLon)
    return CLLocationCoordinate2D(
      latitude: Repro.parkingLotCenter.latitude + latOffset,
      longitude: Repro.parkingLotCenter.longitude + lonOffset
    )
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
