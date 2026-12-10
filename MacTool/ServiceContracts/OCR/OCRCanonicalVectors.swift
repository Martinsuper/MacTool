//
// OCRCanonicalVectors.swift
// MacTool 插件平台 · ServiceContracts 模块
//
// 规范向量（T29-01）：横屏、多语言归一化坐标、竖屏旋转与空结果。
// 向量字符串与同名工厂构造必须逐字节对应（测试以 JSONValue 相等断言）。
//

import CoreTypes
import Foundation

/// OCR 规范向量（T29-01）：横屏、多语言归一化坐标、竖屏旋转
/// 与空结果各一份恰为合法 JSON 且通过请求/响应 schema。
public enum OCRCanonicalVectors {
    /// 横屏请求：4032×3024，EXIF 方向 6（右，宽高互换）。
    public static func landscapeRequest() throws -> OCRRecognizeRequest {
        try OCRRecognizeRequest(
            resourceID: ResourceID("res-ocr-landscape"),
            pixelWidth: 4032,
            pixelHeight: 3024,
            orientation: .right,
            coordinateSpace: .normalizedTopLeft,
            preferredLanguages: ["zh-Hans", "en"],
            recognitionMode: .accurate
        )
    }

    public static let landscapeRequestJSON = """
        {"coordinateSpace":"normalizedTopLeft","orientation":6,\
        "pixelHeight":3024,"pixelWidth":4032,"preferredLanguages":["zh-Hans","en"],\
        "recognitionMode":"accurate","resourceID":"res-ocr-landscape"}
        """

    /// 竖屏旋转请求：3024×4032 存储尺寸，EXIF 方向 8（左）。
    public static func portraitRotatedRequest() throws -> OCRRecognizeRequest {
        try OCRRecognizeRequest(
            resourceID: ResourceID("res-ocr-portrait"),
            pixelWidth: 3024,
            pixelHeight: 4032,
            orientation: .left,
            coordinateSpace: .pixelTopLeft,
            preferredLanguages: ["en"],
            recognitionMode: .fast
        )
    }

    public static let portraitRotatedRequestJSON = """
        {"coordinateSpace":"pixelTopLeft","orientation":8,\
        "pixelHeight":4032,"pixelWidth":3024,"preferredLanguages":["en"],\
        "recognitionMode":"fast","resourceID":"res-ocr-portrait"}
        """

    /// 多语言归一化坐标响应：一块中文行 + 一块英文行。
    public static func multilingualResponse() throws -> OCRRecognizeResponse {
        try OCRRecognizeResponse(
            blocks: [
                try OCRTextBlock(
                    text: "你好世界",
                    lines: [
                        try OCRTextLine(
                            text: "你好世界",
                            boundingBox: OCRBoundingBox(x: 0.1, y: 0.2, width: 0.4, height: 0.1),
                            confidence: 0.95
                        )
                    ],
                    boundingBox: OCRBoundingBox(x: 0.1, y: 0.2, width: 0.4, height: 0.1),
                    confidence: 0.95,
                    detectedLanguage: "zh-Hans"
                ),
                try OCRTextBlock(
                    text: "Hello world",
                    lines: [
                        try OCRTextLine(
                            text: "Hello world",
                            boundingBox: OCRBoundingBox(x: 0.1, y: 0.35, width: 0.5, height: 0.1),
                            confidence: 0.9
                        )
                    ],
                    boundingBox: OCRBoundingBox(x: 0.1, y: 0.35, width: 0.5, height: 0.1),
                    confidence: 0.9,
                    detectedLanguage: "en"
                )
            ],
            coordinateSpace: .normalizedTopLeft,
            detectedLanguages: ["zh-Hans", "en"]
        )
    }

    public static let multilingualResponseJSON = """
        {"blocks":[{"boundingBox":{"height":0.1,"width":0.4,"x":0.1,"y":0.2},\
        "confidence":0.95,"detectedLanguage":"zh-Hans",\
        "lines":[{"boundingBox":{"height":0.1,"width":0.4,"x":0.1,"y":0.2},\
        "confidence":0.95,"text":"你好世界"}],"text":"你好世界"},\
        {"boundingBox":{"height":0.1,"width":0.5,"x":0.1,"y":0.35},\
        "confidence":0.9,"detectedLanguage":"en",\
        "lines":[{"boundingBox":{"height":0.1,"width":0.5,"x":0.1,"y":0.35},\
        "confidence":0.9,"text":"Hello world"}],"text":"Hello world"}],\
        "coordinateSpace":"normalizedTopLeft","detectedLanguages":["zh-Hans","en"]}
        """

    /// 空结果：无块、无行、无检测语言，合法且非错误。
    public static func emptyResponse() throws -> OCRRecognizeResponse {
        try OCRRecognizeResponse(
            blocks: [],
            coordinateSpace: .normalizedTopLeft,
            detectedLanguages: []
        )
    }

    public static let emptyResponseJSON = """
        {"blocks":[],"coordinateSpace":"normalizedTopLeft","detectedLanguages":[]}
        """
}
