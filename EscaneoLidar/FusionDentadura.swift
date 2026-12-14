import ARKit
import AVFoundation
import simd
import UIKit

/// Une muchos cuadros de profundidad de la cámara frontal TrueDepth en un solo modelo de la boca.
///
/// Cómo funciona:
/// 1. ARKit sigue la cara (ARFaceAnchor) y da un mapa de profundidad TrueDepth ~15 veces por segundo.
/// 2. Cada punto se pasa a coordenadas *de la cara*: así, aunque la persona gire la cabeza,
///    los dientes de arriba quedan quietos en ese sistema.
/// 3. Se afina la posición de cada cuadro con ICP (alinear con lo ya escaneado).
/// 4. Los puntos se promedian en vóxeles de 0,35 mm para bajar el ruido.
///
/// Todo lo que toca `voxeles` corre en una sola cola en serie (la del controlador).
final class FusionDentadura {
    struct Voxel {
        var suma: SIMD3<Float>
        var color: SIMD3<Float>
        var peso: Float
    }

    /// Caja de la boca en coordenadas de la cara (metros).
    struct Region {
        var minimo: SIMD3<Float>
        var maximo: SIMD3<Float>
        func contiene(_ p: SIMD3<Float>) -> Bool {
            p.x >= minimo.x && p.x <= maximo.x &&
            p.y >= minimo.y && p.y <= maximo.y &&
            p.z >= minimo.z && p.z <= maximo.z
        }
        var esquinas: [SIMD3<Float>] {
            var r: [SIMD3<Float>] = []
            for x in [minimo.x, maximo.x] { for y in [minimo.y, maximo.y] { for z in [minimo.z, maximo.z] {
                r.append(SIMD3(x, y, z))
            } } }
            return r
        }
    }

    /// Un cuadro listo para procesar (se arma en el hilo de ARKit).
    struct Muestra {
        let profundidad: AVDepthData
        let imagen: CVPixelBuffer
        let intrinsecosImagen: simd_float3x3
        let anchoImagen: Int
        let altoImagen: Int
        /// De coordenadas de cámara (ARKit) a coordenadas de la cara.
        let camaraACara: simd_float4x4
    }

    enum Resultado {
        case integrado(puntos: Int, error: Float?)
        case pocosPuntos
        case alineacionDudosa
    }

    let tamVoxel: Float = 0.00035
    private let tamGrueso: Float = 0.002
    var usarICP = true

    private(set) var voxeles: [SIMD3<Int32>: Voxel] = [:]
    /// Versión gruesa (celdas de 2 mm) para buscar vecinos rápido en el ICP.
    private var gruesa: [SIMD3<Int32>: SIMD4<Float>] = [:]
    private(set) var region: Region?
    private(set) var cuadros = 0
    /// Última corrección del ICP; se usa como punto de partida del siguiente cuadro.
    private var correccion = matrix_identity_float4x4

    var cantidad: Int { voxeles.count }

    func vaciar() {
        voxeles.removeAll(keepingCapacity: false)
        gruesa.removeAll(keepingCapacity: false)
        region = nil
        cuadros = 0
        correccion = matrix_identity_float4x4
    }

    func fijarRegionSiFalta(_ r: Region) {
        if region == nil { region = r }
    }

    /// Caja de la boca a partir de la malla de la cara: se toma la punta de la nariz
    /// (el vértice más adelante) y se baja desde ahí.
    static func region(de cara: ARFaceAnchor) -> Region {
        let v = cara.geometry.vertices
        var nariz = v.first ?? SIMD3<Float>(0, 0, 0.06)
        for p in v where p.z > nariz.z { nariz = p }
        return Region(minimo: SIMD3(nariz.x - 0.042, nariz.y - 0.082, nariz.z - 0.075),
                      maximo: SIMD3(nariz.x + 0.042, nariz.y - 0.010, nariz.z + 0.012))
    }

    // MARK: - Procesar un cuadro

    func procesar(_ m: Muestra) -> Resultado {
        guard let region else { return .pocosPuntos }
        var puntos: [SIMD3<Float>] = []
        var colores: [SIMD3<Float>] = []
        extraer(m, region: region, puntos: &puntos, colores: &colores)
        guard puntos.count >= 400 else { return .pocosPuntos }

        var t = correccion
        var errorICP: Float?
        if usarICP, cuadros >= 3, gruesa.count > 800 {
            if let (nueva, rms) = icp(puntos, inicial: correccion) {
                t = nueva
                correccion = nueva
                errorICP = rms
            } else if cuadros > 8 {
                return .alineacionDudosa
            }
        }

        for i in 0..<puntos.count {
            let p4 = t * SIMD4<Float>(puntos[i], 1)
            let p = SIMD3<Float>(p4.x, p4.y, p4.z)
            let k = clave(p, tamVoxel)
            if var v = voxeles[k] {
                v.suma += p; v.color += colores[i]; v.peso += 1
                voxeles[k] = v
            } else {
                voxeles[k] = Voxel(suma: p, color: colores[i], peso: 1)
            }
            let g = clave(p, tamGrueso)
            gruesa[g, default: .zero] += SIMD4<Float>(p, 1)
        }
        cuadros += 1
        return .integrado(puntos: puntos.count, error: errorICP)
    }

    private func clave(_ p: SIMD3<Float>, _ tam: Float) -> SIMD3<Int32> {
        SIMD3<Int32>(Int32((p.x / tam).rounded(.down)),
                     Int32((p.y / tam).rounded(.down)),
                     Int32((p.z / tam).rounded(.down)))
    }

    /// Saca los puntos 3D (en coordenadas de la cara) que caen dentro de la caja de la boca.
    private func extraer(_ m: Muestra, region: Region,
                         puntos: inout [SIMD3<Float>], colores: inout [SIMD3<Float>]) {
        let datos = m.profundidad.depthDataType == kCVPixelFormatType_DepthFloat32
            ? m.profundidad
            : m.profundidad.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let mapa = datos.depthDataMap
        let ancho = CVPixelBufferGetWidth(mapa)
        let alto = CVPixelBufferGetHeight(mapa)

        // Intrínsecos del mapa de profundidad (en píxeles del propio mapa).
        var fx: Float, fy: Float, cx: Float, cy: Float
        if let cal = datos.cameraCalibrationData, cal.intrinsicMatrixReferenceDimensions.width > 0 {
            let k = cal.intrinsicMatrix
            let e = Float(ancho) / Float(cal.intrinsicMatrixReferenceDimensions.width)
            fx = k[0][0] * e; fy = k[1][1] * e; cx = k[2][0] * e; cy = k[2][1] * e
        } else {
            let k = m.intrinsecosImagen
            let e = Float(ancho) / Float(m.anchoImagen)
            fx = k[0][0] * e; fy = k[1][1] * e
            cx = (k[2][0] - Float(m.anchoImagen) / 2) * e + Float(ancho) / 2
            cy = (k[2][1] - Float(m.altoImagen) / 2) * e + Float(alto) / 2
        }

        // Rectángulo del mapa donde cae la caja de la boca (para no recorrer todo).
        let caraACamara = m.camaraACara.inverse
        var u0 = Float(ancho), u1: Float = 0, v0 = Float(alto), v1: Float = 0
        for e in region.esquinas {
            let c = caraACamara * SIMD4<Float>(e, 1)
            let z = -c.z
            guard z > 0.02 else { u0 = 0; u1 = Float(ancho); v0 = 0; v1 = Float(alto); break }
            let u = fx * c.x / z + cx
            let v = fy * (-c.y) / z + cy
            u0 = min(u0, u); u1 = max(u1, u); v0 = min(v0, v); v1 = max(v1, v)
        }
        let ui = max(1, Int(u0)), uf = min(ancho - 2, Int(u1) + 1)
        let vi = max(1, Int(v0)), vf = min(alto - 2, Int(v1) + 1)
        guard uf > ui, vf > vi else { return }

        let imagen = m.imagen
        CVPixelBufferLockBaseAddress(mapa, .readOnly)
        CVPixelBufferLockBaseAddress(imagen, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(mapa, .readOnly)
            CVPixelBufferUnlockBaseAddress(imagen, .readOnly)
        }
        guard let base = CVPixelBufferGetBaseAddress(mapa) else { return }
        let fila = CVPixelBufferGetBytesPerRow(mapa)

        let hayColor = CVPixelBufferGetPlaneCount(imagen) >= 2
        let baseY = CVPixelBufferGetBaseAddressOfPlane(imagen, 0)
        let baseUV = CVPixelBufferGetBaseAddressOfPlane(imagen, 1)
        let filaY = CVPixelBufferGetBytesPerRowOfPlane(imagen, 0)
        let filaUV = CVPixelBufferGetBytesPerRowOfPlane(imagen, 1)
        let anchoI = CVPixelBufferGetWidthOfPlane(imagen, 0)
        let altoI = CVPixelBufferGetHeightOfPlane(imagen, 0)
        let ki = m.intrinsecosImagen
        let fxi = ki[0][0], fyi = ki[1][1], cxi = ki[2][0], cyi = ki[2][1]

        func prof(_ u: Int, _ v: Int) -> Float {
            base.advanced(by: v * fila).assumingMemoryBound(to: Float32.self)[u]
        }

        puntos.reserveCapacity((uf - ui) * (vf - vi))
        for v in vi...vf {
            for u in ui...uf {
                let d = prof(u, v)
                guard d.isFinite, d > 0.10, d < 0.60 else { continue }
                // Quitar "píxeles voladores" en los bordes (saltos bruscos de profundidad).
                let salto = max(abs(prof(u + 1, v) - d), abs(prof(u - 1, v) - d),
                                abs(prof(u, v + 1) - d), abs(prof(u, v - 1) - d))
                guard salto.isFinite, salto < 0.003 else { continue }

                // Cámara estilo OpenCV (x derecha, y abajo, z adelante) -> cámara ARKit (y arriba, -z adelante).
                let X = (Float(u) - cx) * d / fx
                let Y = (Float(v) - cy) * d / fy
                let c = m.camaraACara * SIMD4<Float>(X, -Y, -d, 1)
                let p = SIMD3<Float>(c.x, c.y, c.z)
                guard region.contiene(p) else { continue }

                var color = SIMD3<Float>(0.85, 0.85, 0.85)
                if hayColor, let by = baseY, let buv = baseUV {
                    let px = Int(fxi * X / d + cxi), py = Int(fyi * Y / d + cyi)
                    if px >= 0, py >= 0, px < anchoI, py < altoI {
                        let yy = Float(by.advanced(by: py * filaY).assumingMemoryBound(to: UInt8.self)[px])
                        let uv = buv.advanced(by: (py / 2) * filaUV).assumingMemoryBound(to: UInt8.self)
                        let cb = Float(uv[(px / 2) * 2]) - 128
                        let cr = Float(uv[(px / 2) * 2 + 1]) - 128
                        color = SIMD3(yy + 1.402 * cr, yy - 0.344136 * cb - 0.714136 * cr, yy + 1.772 * cb) / 255
                        color = simd_clamp(color, SIMD3(repeating: 0), SIMD3(repeating: 1))
                    }
                }
                puntos.append(p)
                colores.append(color)
            }
        }
    }

    // MARK: - ICP (alinear el cuadro con lo ya escaneado)

    /// Devuelve la transformación corregida y el error medio (metros), o nil si no se pudo alinear bien.
    private func icp(_ puntos: [SIMD3<Float>], inicial: simd_float4x4) -> (simd_float4x4, Float)? {
        let maxMuestras = 1500
        let paso = max(1, puntos.count / maxMuestras)
        var muestras: [SIMD3<Float>] = []
        muestras.reserveCapacity(maxMuestras + 1)
        var i = 0
        while i < puntos.count { muestras.append(puntos[i]); i += paso }

        var R = simd_float3x3(SIMD3(inicial.columns.0.x, inicial.columns.0.y, inicial.columns.0.z),
                              SIMD3(inicial.columns.1.x, inicial.columns.1.y, inicial.columns.1.z),
                              SIMD3(inicial.columns.2.x, inicial.columns.2.y, inicial.columns.2.z))
        var t = SIMD3<Float>(inicial.columns.3.x, inicial.columns.3.y, inicial.columns.3.z)
        var rms: Float = 1
        var parejas = 0

        for iter in 0..<10 {
            let radio: Float = iter < 3 ? 0.004 : 0.0025
            var H = [Double](repeating: 0, count: 36)
            var g = [Double](repeating: 0, count: 6)
            var sumaErr: Float = 0
            parejas = 0
            for p in muestras {
                let s = R * p + t
                guard let q = vecino(s, radio: radio) else { continue }
                let e = s - q
                parejas += 1
                sumaErr += simd_length_squared(e)
                // Jacobiano: [-[s]x | I]
                let J: [[Double]] = [
                    [0, Double(s.z), Double(-s.y), 1, 0, 0],
                    [Double(-s.z), 0, Double(s.x), 0, 1, 0],
                    [Double(s.y), Double(-s.x), 0, 0, 0, 1],
                ]
                let ev = [Double(e.x), Double(e.y), Double(e.z)]
                for f in 0..<3 {
                    let jf = J[f]
                    for a in 0..<6 {
                        let ja = jf[a]
                        if ja == 0 { continue }
                        g[a] -= ja * ev[f]
                        for b in 0..<6 { H[a * 6 + b] += ja * jf[b] }
                    }
                }
            }
            guard parejas > max(150, muestras.count * 35 / 100) else { return nil }
            rms = sqrt(sumaErr / Float(parejas))
            guard let x = FusionDentadura.resolver6(H, g) else { return nil }
            let w = SIMD3<Float>(Float(x[0]), Float(x[1]), Float(x[2]))
            let dt = SIMD3<Float>(Float(x[3]), Float(x[4]), Float(x[5]))
            let ang = simd_length(w)
            let Rd = ang > 1e-9 ? simd_float3x3(simd_quatf(angle: ang, axis: w / ang)) : matrix_identity_float3x3
            R = Rd * R
            t = Rd * t + dt
            if ang < 1e-5 && simd_length(dt) < 1e-5 { break }
        }

        // Rechazar correcciones exageradas (la cara ya da una posición buena).
        let angulo = acos(max(-1, min(1, (R[0][0] + R[1][1] + R[2][2] - 1) / 2)))
        guard rms < 0.0016, angulo < 0.12, simd_length(t) < 0.008 else { return nil }

        var m = matrix_identity_float4x4
        m.columns.0 = SIMD4(R.columns.0, 0)
        m.columns.1 = SIMD4(R.columns.1, 0)
        m.columns.2 = SIMD4(R.columns.2, 0)
        m.columns.3 = SIMD4(t, 1)
        return (m, rms)
    }

    /// Punto promedio más cercano en la rejilla gruesa (busca en las 27 celdas vecinas).
    private func vecino(_ p: SIMD3<Float>, radio: Float) -> SIMD3<Float>? {
        let k = clave(p, tamGrueso)
        var mejor: SIMD3<Float>?
        var mejorD = radio * radio
        for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
            guard let c = gruesa[k &+ SIMD3<Int32>(Int32(dx), Int32(dy), Int32(dz))], c.w >= 2 else { continue }
            let q = SIMD3<Float>(c.x, c.y, c.z) / c.w
            let d = simd_distance_squared(p, q)
            if d < mejorD { mejorD = d; mejor = q }
        } } }
        return mejor
    }

    /// Resuelve H x = g (6x6) por eliminación de Gauss con pivoteo.
    static func resolver6(_ H: [Double], _ g: [Double]) -> [Double]? {
        var a = H, b = g
        let n = 6
        for c in 0..<n {
            var piv = c
            for f in (c + 1)..<n where abs(a[f * n + c]) > abs(a[piv * n + c]) { piv = f }
            if abs(a[piv * n + c]) < 1e-12 { return nil }
            if piv != c {
                for k in 0..<n { a.swapAt(c * n + k, piv * n + k) }
                b.swapAt(c, piv)
            }
            for f in (c + 1)..<n {
                let factor = a[f * n + c] / a[c * n + c]
                if factor == 0 { continue }
                for k in c..<n { a[f * n + k] -= factor * a[c * n + k] }
                b[f] -= factor * b[c]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for f in stride(from: n - 1, through: 0, by: -1) {
            var s = b[f]
            for k in (f + 1)..<n { s -= a[f * n + k] * x[k] }
            x[f] = s / a[f * n + f]
        }
        return x
    }

    // MARK: - Resultado

    /// Puntos promediados (posición, color, peso). Solo los vóxeles vistos varias veces.
    func puntosFinales(pesoMinimo: Float = 2) -> [(p: SIMD3<Float>, c: SIMD3<Float>, w: Float)] {
        voxeles.values.compactMap { v in
            v.peso >= pesoMinimo ? (v.suma / v.peso, v.color / v.peso, v.peso) : nil
        }
    }

    /// Vista previa de frente (como espejo), 0,5 mm por píxel.
    func vistaPrevia() -> UIImage? {
        guard let region, !voxeles.isEmpty else { return nil }
        let res: Float = 0.0005
        let ancho = Int((region.maximo.x - region.minimo.x) / res) + 1
        let alto = Int((region.maximo.y - region.minimo.y) / res) + 1
        var zbuf = [Float](repeating: -.infinity, count: ancho * alto)
        var rgba = [UInt8](repeating: 0, count: ancho * alto * 4)
        for v in voxeles.values where v.peso >= 2 {
            let p = v.suma / v.peso
            let x = Int((region.maximo.x - p.x) / res)   // espejo, como la cámara frontal
            let y = Int((region.maximo.y - p.y) / res)
            guard x >= 0, y >= 0, x < ancho, y < alto else { continue }
            let i = y * ancho + x
            if p.z > zbuf[i] {
                zbuf[i] = p.z
                let c = v.color / v.peso
                rgba[i * 4] = UInt8(min(255, c.x * 255))
                rgba[i * 4 + 1] = UInt8(min(255, c.y * 255))
                rgba[i * 4 + 2] = UInt8(min(255, c.z * 255))
                rgba[i * 4 + 3] = 255
            }
        }
        let datos = Data(rgba) as CFData
        guard let proveedor = CGDataProvider(data: datos),
              let cg = CGImage(width: ancho, height: alto, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: ancho * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: proveedor, decode: nil, shouldInterpolate: false,
                               intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
