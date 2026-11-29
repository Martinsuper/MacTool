import AppKit
import CoreGraphics

let args = CommandLine.arguments
let src = URL(fileURLWithPath: args[1])
let dst = URL(fileURLWithPath: args[2])
let x = Int(args[3])! * 2
let y = Int(args[4])! * 2
let w = Int(args[5])! * 2
let h = Int(args[6])! * 2
let original = NSImage(contentsOf: src)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
let cropped = original.cropping(to: CGRect(x: x, y: y, width: w, height: h))!
let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.addPath(CGPath(roundedRect: CGRect(x: 1, y: 1, width: w - 2, height: h - 2),
                   cornerWidth: 32, cornerHeight: 32, transform: nil))
ctx.clip()
ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try rep.representation(using: .png, properties: [:])!.write(to: dst)
