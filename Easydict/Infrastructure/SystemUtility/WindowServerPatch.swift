//
//  WindowServerPatch.swift
//  Easydict
//
//  Created by asdmoment on 2026/4/26.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import ObjectiveC

@available(macOS 26, *)
enum WindowServerPatch {
    // MARK: Internal

    /// Restore AppKit's shared corner-mask cache for registered window subclasses.
    /// The superclass may itself have an override and class enumeration order is undefined.
    static func restoreCornerMask() {
        let selector = NSSelectorFromString("_cornerMask")
        guard let baseline = class_getInstanceMethod(NSWindow.self, selector) else { return }
        let implementation = method_getImplementation(baseline)
        var count: UInt32 = 0
        guard let snapshot = objc_copyClassList(&count) else { return }
        // Read borrowed class references directly. Subscripting the autoreleasing pointer
        // would autorelease class objects, including classes outside the NSObject hierarchy.
        let storage = UnsafeMutableRawPointer(snapshot)
        defer { free(storage) }
        let classes = storage.assumingMemoryBound(to: AnyClass.self)
        for index in 0 ..< Int(count) {
            let candidate: AnyClass = classes[index]
            guard isWindowSubclass(candidate) else { continue }
            var methodCount: UInt32 = 0
            guard let methods = class_copyMethodList(candidate, &methodCount) else { continue }
            defer { free(methods) }
            // Only replace methods declared directly on this class.
            for method in UnsafeBufferPointer(start: methods, count: Int(methodCount))
                where method_getName(method) == selector {
                method_setImplementation(method, implementation)
            }
        }
    }

    // MARK: Private

    private static func isWindowSubclass(_ candidate: AnyClass) -> Bool {
        var ancestor: AnyClass? = class_getSuperclass(candidate)
        while let current = ancestor {
            if current === NSWindow.self { return true }
            ancestor = class_getSuperclass(current)
        }
        return false
    }
}
