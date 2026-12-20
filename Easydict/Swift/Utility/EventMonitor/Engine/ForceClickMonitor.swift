//
//  ForceClickMonitor.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import os

// MARK: - ForceClickMonitor

/// Detects a hard trackpad press while the user drag-selects text in any app.
///
/// Public APIs never deliver other apps' force clicks (global `.pressure` monitors and event taps see nothing),
/// so pressure comes from the private MultitouchSupport framework, resolved with `dlopen` at runtime.
/// When a symbol is missing the monitor stays inert instead of failing.
///
/// - Important: The MultitouchSupport callback is a C function pointer that cannot capture context and runs
///   on a private thread, so it reaches this class through the single `shared` instance. `beginPress()`,
///   `markSelecting()` and `endPress()` run on the main thread; all mutable state sits behind one lock.
final class ForceClickMonitor {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    /// Only the main thread updates the query outcome and the deferred release action.
    final class Press {
        // MARK: Internal

        var querying = false

        func release(_ fallback: @escaping () -> ()) {
            if querying {
                onEmptyRelease = fallback
            } else if !translated {
                fallback()
            }
        }

        func finish(translated: Bool) {
            querying = false
            self.translated = translated
            if !translated { onEmptyRelease?() }
            onEmptyRelease = nil
        }

        // MARK: Private

        private var translated = false
        private var onEmptyRelease: (() -> ())?
    }

    static let shared = ForceClickMonitor()

    /// Called on the main thread when a hard press happens during a selection, while the button is still held.
    var onFire: (() -> ())?

    /// Mouse down anywhere: start a new press.
    func beginPress(_ press: Press) {
        state.withLockUnchecked {
            $0.press = press
            $0.phase = .pressing
        }
    }

    /// The cursor moved far enough from the mouse-down point to count as a text selection.
    func markSelecting() {
        state.withLockUnchecked {
            if $0.phase == .pressing { $0.phase = .selecting }
        }
    }

    func endPress() {
        state.withLockUnchecked {
            $0.phase = .idle
            $0.press = nil
        }
    }

    /// Call after checking the drag target, while the same press is active.
    func confirm(_ press: Press) {
        state.withLockUnchecked {
            guard $0.press === press, let api = Self.api, let actuator = $0.actuator else { return }
            _ = api.actuate(actuator, Constants.hapticActuationID, 0, 0, 0)
        }
    }

    /// Starts reading trackpad pressure. Safe to call repeatedly.
    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard wakeObserver == nil, Self.api != nil else { return }

        startDevices()
        // The contact frame callbacks stop delivering after sleep, so rebuild the devices on wake.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopDevices()
            self?.startDevices()
        }
    }

    /// Stops reading trackpad pressure. Safe to call repeatedly.
    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let wakeObserver else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        self.wakeObserver = nil
        stopDevices()
    }

    // MARK: Private

    private enum Constants {
        /// Raw pressure: a resting finger reads 20-60, a normal click up to about 270, a hard press 990 and up.
        static let firePressure: Float = 450
        static let hapticActuationID: Int32 = 6
        /// `MTTouch` is 96 bytes and its `Float` pressure sits at byte 52.
        static let touchStride = 96
        static let pressureOffset = 52
    }

    private enum Phase {
        case idle
        case pressing
        case selecting
        case fired
    }

    private struct State {
        var phase = Phase.idle
        var press: Press?
        var actuator: UnsafeMutableRawPointer?
    }

    /// Reads the strongest pressure among a frame's touches.
    private static let contactFrameCallback: MultitouchAPI.ContactFrameCallback = { _, touches, count, _, _ in
        guard let touches else { return 0 }
        var pressure: Float = 0
        for index in 0 ..< Int(count) {
            let offset = index * Constants.touchStride + Constants.pressureOffset
            pressure = max(pressure, touches.load(fromByteOffset: offset, as: Float.self))
        }
        ForceClickMonitor.shared.handle(pressure: pressure)
        return 0
    }

    /// Resolved on first use, so nothing is loaded or logged while the feature is off.
    private static let api: MultitouchAPI? = {
        let api = MultitouchAPI()
        if api == nil {
            logWarn("MultitouchSupport is unavailable, force click translate is disabled")
        }
        return api
    }()

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private var devices: CFArray?
    private var wakeObserver: NSObjectProtocol?

    /// Delivers `onFire` once per press, only after the selection started.
    private func handle(pressure: Float) {
        guard pressure >= Constants.firePressure else { return }
        let press: Press? = state.withLockUnchecked {
            guard $0.phase == .selecting else { return nil }
            $0.phase = .fired
            return $0.press
        }
        guard let press else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, state.withLockUnchecked({ $0.press === press && $0.phase == .fired }) else { return }
            onFire?()
        }
    }

    private func startDevices() {
        guard let api = Self.api, let list = api.createDeviceList() else { return }
        let devices = Unmanaged<CFArray>.fromOpaque(list).takeRetainedValue()
        self.devices = devices

        var actuator: UnsafeMutableRawPointer?
        for index in 0 ..< CFArrayGetCount(devices) {
            guard let device = CFArrayGetValueAtIndex(devices, index) else { continue }
            if actuator == nil {
                actuator = openActuator(of: device, api: api)
            }
            api.registerCallback(device, Self.contactFrameCallback)
            api.startDevice(device, 0)
        }
        state.withLockUnchecked { $0.actuator = actuator }
    }

    private func stopDevices() {
        guard let api = Self.api else { return }
        if let devices {
            for index in 0 ..< CFArrayGetCount(devices) {
                guard let device = CFArrayGetValueAtIndex(devices, index) else { continue }
                api.stopDevice(device)
                api.unregisterCallback(device, Self.contactFrameCallback)
            }
            self.devices = nil
        }

        // Taking the actuator out under the lock guarantees no callback uses it once it is closed.
        let actuator = state.withLockUnchecked {
            let actuator = $0.actuator
            $0.phase = .idle
            $0.press = nil
            $0.actuator = nil
            return actuator
        }
        if let actuator {
            _ = api.closeActuator(actuator)
            Unmanaged<AnyObject>.fromOpaque(actuator).release()
        }
    }

    private func openActuator(of device: UnsafeRawPointer, api: MultitouchAPI) -> UnsafeMutableRawPointer? {
        var deviceID: UInt64 = 0
        guard api.deviceID(device, &deviceID) == 0, let actuator = api.createActuator(deviceID) else { return nil }
        guard api.openActuator(actuator) == 0 else {
            Unmanaged<AnyObject>.fromOpaque(actuator).release()
            return nil
        }
        return actuator
    }
}

// MARK: - MultitouchAPI

/// The MultitouchSupport functions used by `ForceClickMonitor`, or `nil` when any is missing.
private struct MultitouchAPI {
    // MARK: Lifecycle

    init?() {
        guard let handle = dlopen(Self.path, RTLD_NOW) else { return nil }
        guard let createDeviceList: CreateDeviceList = Self.symbol("MTDeviceCreateList", in: handle),
              let registerCallback: RegisterCallback = Self.symbol("MTRegisterContactFrameCallback", in: handle),
              let unregisterCallback: RegisterCallback = Self.symbol("MTUnregisterContactFrameCallback", in: handle),
              let startDevice: StartDevice = Self.symbol("MTDeviceStart", in: handle),
              let stopDevice: StopDevice = Self.symbol("MTDeviceStop", in: handle),
              let deviceID: DeviceID = Self.symbol("MTDeviceGetDeviceID", in: handle),
              let createActuator: CreateActuator = Self.symbol("MTActuatorCreateFromDeviceID", in: handle),
              let openActuator: ActuatorCall = Self.symbol("MTActuatorOpen", in: handle),
              let closeActuator: ActuatorCall = Self.symbol("MTActuatorClose", in: handle),
              let actuate: Actuate = Self.symbol("MTActuatorActuate", in: handle)
        else { return nil }

        self.createDeviceList = createDeviceList
        self.registerCallback = registerCallback
        self.unregisterCallback = unregisterCallback
        self.startDevice = startDevice
        self.stopDevice = stopDevice
        self.deviceID = deviceID
        self.createActuator = createActuator
        self.openActuator = openActuator
        self.closeActuator = closeActuator
        self.actuate = actuate
    }

    // MARK: Internal

    /// `int callback(void *device, MTTouch *touches, int count, double timestamp, int frame)`
    typealias ContactFrameCallback = @convention(c) (
        UnsafeRawPointer?, UnsafeRawPointer?, Int32, Double, Int32
    )
        -> Int32

    typealias CreateDeviceList = @convention(c) () -> UnsafeRawPointer?
    typealias RegisterCallback = @convention(c) (UnsafeRawPointer, ContactFrameCallback) -> ()
    typealias StartDevice = @convention(c) (UnsafeRawPointer, Int32) -> ()
    typealias StopDevice = @convention(c) (UnsafeRawPointer) -> ()
    typealias DeviceID = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    typealias CreateActuator = @convention(c) (UInt64) -> UnsafeMutableRawPointer?
    typealias ActuatorCall = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias Actuate = @convention(c) (UnsafeMutableRawPointer, Int32, UInt32, Float, Float) -> Int32

    /// Create rule: the returned `CFArray` is owned by the caller.
    let createDeviceList: CreateDeviceList
    let registerCallback: RegisterCallback
    let unregisterCallback: RegisterCallback
    let startDevice: StartDevice
    let stopDevice: StopDevice
    let deviceID: DeviceID
    /// Create rule: the returned actuator is owned by the caller.
    let createActuator: CreateActuator
    let openActuator: ActuatorCall
    let closeActuator: ActuatorCall
    let actuate: Actuate

    // MARK: Private

    private static let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"

    private static func symbol<T>(_ name: String, in handle: UnsafeMutableRawPointer) -> T? {
        guard let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }
}
