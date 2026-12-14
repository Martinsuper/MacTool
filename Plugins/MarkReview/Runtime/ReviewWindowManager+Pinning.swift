//
// ReviewWindowManager+Pinning.swift
// MacTool 插件平台 · MarkReview 插件 · Runtime
//
// 钉位子系统（自 ReviewWindowManager 拆出，控制类体长度）：
// 槽位占用、钉住/取消/展开语义与旧版 set_window_pin 对等。
//
import AppKit
import Foundation

extension ReviewWindowManager {
    // MARK: - 钉位（与旧版 set_window_pin / expanded / pin_next 对等）

    /// 当前槽位占用（已钉且占槽的窗口，含主窗；总览窗 pinned 但无槽位不计）。
    func slotOccupancy() -> [SlotOccupancyData] {
        metas.compactMap { label, meta in
            guard meta.pinned, let slot = meta.slot else { return nil }
            return SlotOccupancyData(slot: slot, label: label, title: documents[label]?.title)
        }
        .sorted {
            (ReviewSlots.order.firstIndex(of: $0.slot) ?? .max) < (ReviewSlots.order.firstIndex(of: $1.slot) ?? .max)
        }
    }

    func pinState(for label: String) -> WindowPinStateData {
        Self.pinData(meta(for: label))
    }

    func setPin(label: String, slot: String?) throws -> WindowPinStateData {
        guard let entry = windows[label] else {
            throw MarkReviewBridgeFailure(message: "窗口不存在")
        }
        var meta = meta(for: label)
        if let slot {
            guard ReviewSlots.order.contains(slot) else {
                throw MarkReviewBridgeFailure(message: "未知槽位：\(slot)")
            }
            if let occupant = slotOccupancy().first(where: { $0.slot == slot && $0.label != label }) {
                throw MarkReviewBridgeFailure(message: "槽位 \(ReviewSlots.label(slot)) 已被 \(occupant.label) 占用")
            }
            if !meta.pinned {
                meta.savedGeometry = Self.geometry(of: entry.panel)
            }
            meta.programmaticMoveUntil = Self.nowMillis() + ReviewSlots.programmaticSuppressMs
            meta.pinned = true
            meta.slot = slot
            meta.expanded = false
            meta.degraded = false
            metas[label] = meta
            if let rect = screenRect(for: entry.panel) {
                applyFrame(entry.panel, Self.slotCompactFrame(slot, rect))
            }
            applyLevel(front: true, entry: entry)
        } else {
            meta.programmaticMoveUntil = Self.nowMillis() + ReviewSlots.programmaticSuppressMs
            meta.pinned = false
            meta.slot = nil
            meta.expanded = false
            meta.degraded = false
            metas[label] = meta
            if let saved = meta.savedGeometry {
                applyFrame(entry.panel, Self.frame(from: saved))
            }
            applyLevel(front: true, entry: entry)
        }
        saveWindowState()
        return Self.pinData(meta)
    }

    func pinNext(label: String) throws -> WindowPinStateData {
        if meta(for: label).pinned {
            return try setPin(label: label, slot: nil)
        }
        let occupied = Set(slotOccupancy().filter { $0.label != label }.map(\.slot))
        guard let free = ReviewSlots.order.first(where: { !occupied.contains($0) }) else {
            throw MarkReviewBridgeFailure(message: "没有空闲槽位")
        }
        return try setPin(label: label, slot: free)
    }

    func setExpanded(label: String, expanded: Bool) throws -> WindowPinStateData {
        guard let entry = windows[label] else {
            throw MarkReviewBridgeFailure(message: "窗口不存在")
        }
        var meta = meta(for: label)
        if meta.expanded == expanded {
            return Self.pinData(meta)
        }
        guard let rect = screenRect(for: entry.panel) else {
            throw MarkReviewBridgeFailure(message: "无法获取显示器信息")
        }
        meta.programmaticMoveUntil = Self.nowMillis() + ReviewSlots.programmaticSuppressMs
        if expanded {
            if meta.savedGeometry == nil {
                meta.savedGeometry = Self.geometry(of: entry.panel)
            }
            let width = rect.width * 0.75
            let height = rect.height * 0.8
            applyFrame(entry.panel, NSRect(
                x: rect.minX + (rect.width - width) / 2,
                y: rect.minY + (rect.height - height) / 2,
                width: width,
                height: height
            ))
            meta.expanded = true
        } else {
            if meta.pinned, let slot = meta.slot {
                applyFrame(entry.panel, Self.slotCompactFrame(slot, rect))
            } else if let saved = meta.savedGeometry {
                applyFrame(entry.panel, Self.frame(from: saved))
            }
            meta.expanded = false
        }
        metas[label] = meta
        saveWindowState()
        return Self.pinData(meta)
    }
}
