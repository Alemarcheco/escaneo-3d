import Foundation
import ModelIO
import simd

/// Convierte la nube de puntos de la boca en una malla de triángulos.
///
/// La arcada dental es más o menos un arco, así que los puntos se "desenrollan" sobre un cilindro
/// vertical detrás de los dientes: ángulo (izquierda–derecha) y altura. En cada celda de 0,4 mm
/// se queda la distancia al eje más votada (mediana) y se promedian las cercanas. Así se ven bien
/// los dientes de adelante y los de los lados.
enum MallaDentadura {
    struct Malla {
        var vertices: [SIMD3<Float>]
        var triangulos: [SIMD3<UInt32>]
    }

    enum Fallo: LocalizedError {
        case pocosDatos
        var errorDescription: String? {
            "Hay muy pocos datos para formar la malla. Escanea más tiempo, más cerca (20–30 cm) y con buena luz."
        }
    }

    static func construir(_ puntos: [(p: SIMD3<Float>, c: SIMD3<Float>, w: Float)]) throws -> Malla {
        guard puntos.count > 2000 else { throw Fallo.pocosDatos }

        // 1) Eje del cilindro: unos 28 mm detrás de los dientes de adelante.
        var frente = puntos.filter { abs($0.p.x) < 0.006 }.map { $0.p.z }
        if frente.count < 50 { frente = puntos.map { $0.p.z } }
        frente.sort()
        let zFrente = frente[frente.count * 3 / 4]
        let ejeZ = zFrente - 0.028

        // 2) Rejilla (ángulo, altura).
        let radioRef: Float = 0.028
        let paso: Float = 0.0004
        let dTheta = paso / radioRef
        let thetaMin: Float = -1.75, thetaMax: Float = 1.75
        var yMin = Float.infinity, yMax = -Float.infinity
        for q in puntos { yMin = min(yMin, q.p.y); yMax = max(yMax, q.p.y) }
        let nI = Int((thetaMax - thetaMin) / dTheta) + 1
        let nJ = Int((yMax - yMin) / paso) + 1
        guard nI > 2, nJ > 2 else { throw Fallo.pocosDatos }

        var celdas = [[(r: Float, w: Float)]](repeating: [], count: nI * nJ)
        for q in puntos {
            let dx = q.p.x, dz = q.p.z - ejeZ
            let r = (dx * dx + dz * dz).squareRoot()
            guard r > 0.008 else { continue }
            let th = atan2(dx, dz)
            let i = Int((th - thetaMin) / dTheta), j = Int((q.p.y - yMin) / paso)
            guard i >= 0, i < nI, j >= 0, j < nJ else { continue }
            celdas[j * nI + i].append((r, q.w))
        }

        // 3) Mediana ponderada + promedio de lo cercano (descarta capas sueltas, p. ej. el labio).
        var R = [Float](repeating: .nan, count: nI * nJ)
        for k in 0..<celdas.count where !celdas[k].isEmpty {
            let lista = celdas[k].sorted { $0.r < $1.r }
            let total = lista.reduce(0) { $0 + $1.w }
            if total < 3 { continue }
            var acum: Float = 0
            var med = lista[0].r
            for e in lista { acum += e.w; if acum >= total / 2 { med = e.r; break } }
            var s: Float = 0, sw: Float = 0
            for e in lista where abs(e.r - med) < 0.0012 { s += e.r * e.w; sw += e.w }
            R[k] = sw > 0 ? s / sw : med
        }

        // 4) Rellenar huecos chicos y suavizar un poco.
        for _ in 0..<2 { R = rellenar(R, nI, nJ) }
        R = suavizar(R, nI, nJ)

        // 5) Quitar pedazos sueltos (ruido).
        R = soloPiezasGrandes(R, nI, nJ)

        // 6) Triángulos.
        var indice = [Int32](repeating: -1, count: nI * nJ)
        var vertices: [SIMD3<Float>] = []
        for j in 0..<nJ { for i in 0..<nI {
            let r = R[j * nI + i]
            guard !r.isNaN else { continue }
            let th = thetaMin + (Float(i) + 0.5) * dTheta
            let y = yMin + (Float(j) + 0.5) * paso
            indice[j * nI + i] = Int32(vertices.count)
            vertices.append(SIMD3(r * sin(th), y, ejeZ + r * cos(th)))
        } }

        func unidos(_ a: Int, _ b: Int) -> Bool { abs(R[a] - R[b]) < 0.0015 }
        var tris: [SIMD3<UInt32>] = []
        for j in 0..<(nJ - 1) { for i in 0..<(nI - 1) {
            let a = j * nI + i, b = a + 1, c = a + nI, d = c + 1
            let va = indice[a] >= 0, vb = indice[b] >= 0, vc = indice[c] >= 0, vd = indice[d] >= 0
            func t(_ x: Int, _ y: Int, _ z: Int) {
                guard unidos(x, y), unidos(y, z), unidos(x, z) else { return }
                tris.append(SIMD3(UInt32(indice[x]), UInt32(indice[y]), UInt32(indice[z])))
            }
            if va && vb && vc && vd {
                t(a, b, c); t(b, d, c)
            } else if va && vb && vc { t(a, b, c) }
            else if vb && vd && vc { t(b, d, c) }
            else if va && vb && vd { t(a, b, d) }
            else if va && vd && vc { t(a, d, c) }
        } }
        guard tris.count > 500 else { throw Fallo.pocosDatos }
        return Malla(vertices: vertices, triangulos: tris)
    }

    private static func rellenar(_ R: [Float], _ nI: Int, _ nJ: Int) -> [Float] {
        var S = R
        for j in 1..<(nJ - 1) { for i in 1..<(nI - 1) where R[j * nI + i].isNaN {
            var s: Float = 0, n = 0
            for dj in -1...1 { for di in -1...1 {
                let v = R[(j + dj) * nI + i + di]
                if !v.isNaN { s += v; n += 1 }
            } }
            if n >= 5 { S[j * nI + i] = s / Float(n) }
        } }
        return S
    }

    private static func suavizar(_ R: [Float], _ nI: Int, _ nJ: Int) -> [Float] {
        var S = R
        for j in 1..<(nJ - 1) { for i in 1..<(nI - 1) {
            let c = R[j * nI + i]
            guard !c.isNaN else { continue }
            var s: Float = 0, sw: Float = 0
            for dj in -1...1 { for di in -1...1 {
                let v = R[(j + dj) * nI + i + di]
                guard !v.isNaN, abs(v - c) < 0.001 else { continue }
                let w: Float = (di == 0 && dj == 0) ? 4 : ((di == 0 || dj == 0) ? 2 : 1)
                s += v * w; sw += w
            } }
            S[j * nI + i] = s / sw
        } }
        return S
    }

    private static func soloPiezasGrandes(_ R: [Float], _ nI: Int, _ nJ: Int) -> [Float] {
        var etiqueta = [Int32](repeating: -1, count: nI * nJ)
        var tamanos: [Int] = []
        var pila: [Int] = []
        for inicio in 0..<(nI * nJ) where !R[inicio].isNaN && etiqueta[inicio] < 0 {
            let id = Int32(tamanos.count)
            var n = 0
            etiqueta[inicio] = id
            pila.append(inicio)
            while let k = pila.popLast() {
                n += 1
                let i = k % nI, j = k / nI
                for (di, dj) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let ii = i + di, jj = j + dj
                    guard ii >= 0, ii < nI, jj >= 0, jj < nJ else { continue }
                    let v = jj * nI + ii
                    guard etiqueta[v] < 0, !R[v].isNaN, abs(R[v] - R[k]) < 0.0015 else { continue }
                    etiqueta[v] = id
                    pila.append(v)
                }
            }
            tamanos.append(n)
        }
        guard let mayor = tamanos.max() else { return R }
        let minimo = max(150, mayor / 20)
        var S = R
        for k in 0..<S.count where etiqueta[k] >= 0 && tamanos[Int(etiqueta[k])] < minimo { S[k] = .nan }
        return S
    }

    // MARK: - Sólido para imprimir

    /// Le da grosor a la superficie: una tapa trasera a 2 mm detrás del punto más hundido
    /// y paredes en todos los bordes. Queda un sólido cerrado que un programa de impresión 3D acepta.
    static func solido(_ m: Malla) -> Malla {
        // Mismo eje que la superficie: se recalcula con el promedio de x≈0.
        let n = m.vertices.count
        var ejeZ: Float = 0
        var zs = m.vertices.filter { abs($0.x) < 0.004 }.map { $0.z }
        if zs.isEmpty { zs = m.vertices.map { $0.z } }
        zs.sort()
        ejeZ = zs[zs.count * 3 / 4] - 0.028
        var rMin = Float.infinity
        for v in m.vertices {
            let r = (v.x * v.x + (v.z - ejeZ) * (v.z - ejeZ)).squareRoot()
            rMin = min(rMin, r)
        }
        let rAtras = max(0.004, rMin - 0.002)
        var vertices = m.vertices
        for v in m.vertices {
            let dx = v.x, dz = v.z - ejeZ
            let r = max(1e-6, (dx * dx + dz * dz).squareRoot())
            vertices.append(SIMD3(dx / r * rAtras, v.y, ejeZ + dz / r * rAtras))
        }
        var tris = m.triangulos
        for t in m.triangulos {
            tris.append(SIMD3(t.z + UInt32(n), t.y + UInt32(n), t.x + UInt32(n)))
        }
        // Bordes: aristas usadas por un solo triángulo.
        var conteo: [UInt64: Int] = [:]
        func claveArista(_ a: UInt32, _ b: UInt32) -> UInt64 {
            let (x, y) = a < b ? (a, b) : (b, a)
            return UInt64(x) << 32 | UInt64(y)
        }
        for t in m.triangulos {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] { conteo[claveArista(a, b), default: 0] += 1 }
        }
        let N = UInt32(n)
        for t in m.triangulos {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] where conteo[claveArista(a, b)] == 1 {
                tris.append(SIMD3(b, a, a + N))
                tris.append(SIMD3(b, a + N, b + N))
            }
        }
        return Malla(vertices: vertices, triangulos: tris)
    }

    // MARK: - Guardar

    /// STL binario en milímetros (lo que esperan Cura, PrusaSlicer, Meshmixer, etc.).
    static func guardarSTL(_ m: Malla, en url: URL) throws {
        var d = Data()
        var cab = Data("Escaner 3D - dentadura (mm)".utf8)
        cab.append(Data(count: 80 - cab.count))
        d.append(cab)
        var cuenta = UInt32(m.triangulos.count)
        withUnsafeBytes(of: &cuenta) { d.append(contentsOf: $0) }
        d.reserveCapacity(d.count + m.triangulos.count * 50)
        func f(_ x: Float) { var v = x; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
        for t in m.triangulos {
            let a = m.vertices[Int(t.x)] * 1000, b = m.vertices[Int(t.y)] * 1000, c = m.vertices[Int(t.z)] * 1000
            var nrm = simd_cross(b - a, c - a)
            let l = simd_length(nrm)
            nrm = l > 0 ? nrm / l : .zero
            f(nrm.x); f(nrm.y); f(nrm.z)
            for v in [a, b, c] { f(v.x); f(v.y); f(v.z) }
            d.append(contentsOf: [0, 0])
        }
        try d.write(to: url)
    }

    /// OBJ en milímetros.
    static func guardarOBJ(_ m: Malla, en url: URL) throws {
        var s = "# Escaner 3D - dentadura (unidades: mm)\n"
        s.reserveCapacity(m.vertices.count * 32 + m.triangulos.count * 24)
        for v in m.vertices {
            s += String(format: "v %.3f %.3f %.3f\n", v.x * 1000, v.y * 1000, v.z * 1000)
        }
        for t in m.triangulos { s += "f \(t.x + 1) \(t.y + 1) \(t.z + 1)\n" }
        try s.write(to: url, atomically: true, encoding: .utf8)
    }

    /// USDZ en metros (tamaño real en realidad aumentada).
    static func guardarUSDZ(_ m: Malla, en url: URL) throws {
        guard MDLAsset.canExportFileExtension("usdz") else { return }
        let datosV = m.vertices.withUnsafeBufferPointer { b -> Data in
            var d = Data(capacity: b.count * 12)
            for v in b { var x = v.x, y = v.y, z = v.z
                withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
                withUnsafeBytes(of: &y) { d.append(contentsOf: $0) }
                withUnsafeBytes(of: &z) { d.append(contentsOf: $0) }
            }
            return d
        }
        var indices: [UInt32] = []
        indices.reserveCapacity(m.triangulos.count * 3)
        for t in m.triangulos { indices += [t.x, t.y, t.z] }
        let datosI = indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let material = MDLMaterial(name: "diente", scatteringFunction: MDLPhysicallyPlausibleScatteringFunction())
        material.setProperty(MDLMaterialProperty(name: "baseColor", semantic: .baseColor,
                                                 float3: SIMD3<Float>(0.93, 0.91, 0.86)))
        let sub = MDLSubmesh(indexBuffer: MDLMeshBufferData(type: .index, data: datosI),
                             indexCount: indices.count, indexType: .uInt32,
                             geometryType: .triangles, material: material)
        let desc = MDLVertexDescriptor()
        desc.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0)
        desc.layouts[0] = MDLVertexBufferLayout(stride: 12)
        let malla = MDLMesh(vertexBuffer: MDLMeshBufferData(type: .vertex, data: datosV),
                            vertexCount: m.vertices.count, descriptor: desc, submeshes: [sub])
        malla.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
        malla.name = "dentadura"
        let asset = MDLAsset()
        asset.add(malla)
        try asset.export(to: url)
    }

    /// Nube de puntos con color, mismo formato PLY que el resto de la app (metros).
    static func guardarPLY(_ puntos: [(p: SIMD3<Float>, c: SIMD3<Float>, w: Float)], en url: URL) throws {
        var d = Data("""
        ply
        format binary_little_endian 1.0
        comment Escaner 3D - dentadura (TrueDepth)
        element vertex \(puntos.count)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header\n
        """.utf8)
        d.reserveCapacity(d.count + puntos.count * 15)
        for q in puntos {
            var x = q.p.x, y = q.p.y, z = q.p.z
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: &y) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: &z) { d.append(contentsOf: $0) }
            let c = simd_clamp(q.c, SIMD3(repeating: 0), SIMD3(repeating: 1)) * 255
            d.append(contentsOf: [UInt8(c.x), UInt8(c.y), UInt8(c.z)])
        }
        try d.write(to: url)
    }
}
