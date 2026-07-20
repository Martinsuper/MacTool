//  Filter.swift
//  曲线峰值滤波, 用于去除滚动的起始抖动

import Cocoa

class ScrollFilter {

    // 原实现每帧把 curveWindow 重建成 5 元素数组, 但全程只有 [0](value() 读取)与 [1]
    // (下一次 polish 的 first)会被读到, 中间三个平滑点从不使用。用两个标量分别保存这两个
    // 元素即可, 数值行为与原实现逐帧完全一致, 省掉每帧两个数组分配(在 DisplayLink 线程上)。
    // 递推关系(由 polish 展开): w1' = 0.77·w1 + 0.23·nextValue; value() 读的 w0' = 旧 w1。
    private var w0Y = 0.0
    private var w1Y = 0.0
    private var w0X = 0.0
    private var w1X = 0.0

    // 填充值
    public func fill(with nextValue: ( y: Double, x: Double )) -> ( y: Double, x: Double ) {
        w0Y = w1Y
        w1Y = 0.77 * w1Y + 0.23 * nextValue.y
        w0X = w1X
        w1X = 0.77 * w1X + 0.23 * nextValue.x
        return value()
    }
    // 获取值
    public func value() -> ( y: Double, x: Double ) {
        return ( y: w0Y, x: w0X )
    }
    // 清空
    public func reset() {
        w0Y = 0.0
        w1Y = 0.0
        w0X = 0.0
        w1X = 0.0
    }

}
