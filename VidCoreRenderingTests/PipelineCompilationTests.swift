import Metal
import XCTest
@testable import VidCoreEngine

/// Compiles every compute kernel in the app's shader library, so a broken shader fails here
/// rather than silently dropping a stage at runtime (`RenderFallbacks`).
final class PipelineCompilationTests: XCTestCase {
    func testEveryKernelCompiles() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try XCTUnwrap(device.makeDefaultLibrary(bundle: Bundle(for: RenderingEngine.self)))
        var failures: [String] = []
        var compiled = 0
        for name in library.functionNames.sorted() {
            guard let function = library.makeFunction(name: name), function.functionType == .kernel else { continue }
            let constants = function.functionConstantsDictionary.values
            if constants.isEmpty {
                do {
                    _ = try device.makeComputePipelineState(function: function)
                    compiled += 1
                } catch {
                    failures.append("\(name): \(error.localizedDescription)")
                }
                continue
            }
            // Specialise with every Boolean constant off, then on; other constants zero.
            for flag in [false, true] {
                let values = MTLFunctionConstantValues()
                for constant in constants {
                    switch constant.type {
                    case .bool:
                        var value = flag
                        values.setConstantValue(&value, type: .bool, index: constant.index)
                    case .uint, .int, .ushort, .short, .uchar, .char:
                        var value: UInt32 = 0
                        values.setConstantValue(&value, type: constant.type, index: constant.index)
                    case .float:
                        var value: Float = 0
                        values.setConstantValue(&value, type: .float, index: constant.index)
                    default:
                        continue
                    }
                }
                do {
                    let specialized = try library.makeFunction(name: name, constantValues: values)
                    _ = try device.makeComputePipelineState(function: specialized)
                    compiled += 1
                } catch {
                    failures.append("\(name) [constants \(flag)]: \(error.localizedDescription)")
                }
            }
        }
        XCTAssertGreaterThan(compiled, 0, "no compute kernels found: the default library was not loaded")
        XCTAssert(failures.isEmpty, failures.joined(separator: "\n"))
    }
}
