#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  MainRunLoopScheduler.swift
//  MacTool
//
//  Adapted from capcap (https://github.com/realskyrin/capcap)
//  Copyright (c) 2026 realskyrin — MIT License

import Foundation

enum MainRunLoopScheduler {
    static func perform(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            work()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    static func performInDefaultMode(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
            work()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

#endif
