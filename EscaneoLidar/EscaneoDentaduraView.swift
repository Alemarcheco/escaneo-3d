import SwiftUI
import ARKit
import SceneKit

/// Escaneo de la dentadura con la cámara frontal TrueDepth (la de Face ID).
///
/// El LiDAR de atrás no sirve para dientes: mide desde ~25 cm con una rejilla de solo 256x192 puntos
/// (cada punto cubre varios milímetros). La TrueDepth está hecha para medir caras de cerca y da
/// mucho más detalle, y además permite verse en la pantalla mientras se escanea.
final class ControladorDentadura: NSObject, ObservableObject, ARSessionDelegate {
    enum Estado { case listo, capturando, pausado }

    @Published var estado: Estado = .listo
    @Published var aviso = "Pon el iPhone frente a tu cara, a unos 25 cm, y muestra los dientes."
    @Published var distanciaCm: Int?
    @Published var puntos = 0
    @Published var cuadros = 0
    @Published var errorICPmm: Float?
    @Published var vistaPrevia: UIImage?
    @Published var guardando = false
    @Published var mensajeFinal: String?
    @Published var ultimosArchivos: [URL] = []
    @Published var usarICP = true { didSet { let v = usarICP; cola.async { self.fusion.usarICP = v } } }

    static var soportado: Bool { ARFaceTrackingConfiguration.isSupported }

    private weak var vista: ARSCNView?
    private let fusion = FusionDentadura()
    private let cola = DispatchQueue(label: "dentadura.fusion", qos: .userInitiated)
    private var ocupado = false
    private var ultimaProfundidad: TimeInterval = 0
    private var ultimaUI: TimeInterval = 0
    private var ultimaVista: TimeInterval = 0
    private var poseAnterior: simd_float4x4?
    private var avisoProceso: String?

    func conectar(_ vista: ARSCNView) {
        self.vista = vista
        vista.session.delegate = self
        arrancarSesion()
    }

    func arrancarSesion() {
        guard let vista, ControladorDentadura.soportado else {
            aviso = "Este iPhone no tiene cámara TrueDepth (Face ID)."
            return
        }
        let config = ARFaceTrackingConfiguration()
        config.isLightEstimationEnabled = false
        config.maximumNumberOfTrackedFaces = 1
        vista.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func pausarSesion() { vista?.session.pause() }

    func alternarCaptura() {
        switch estado {
        case .listo, .pausado: estado = .capturando
        case .capturando: estado = .pausado
        }
    }

    func reiniciar() {
        estado = .listo
        cola.async {
            self.fusion.vaciar()
            DispatchQueue.main.async {
                self.puntos = 0; self.cuadros = 0; self.vistaPrevia = nil; self.errorICPmm = nil
            }
        }
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let cara = frame.anchors.compactMap { $0 as? ARFaceAnchor }.first(where: { $0.isTracked })
        let t = frame.timestamp

        var distancia: Float?
        var rapido = false
        if let cara {
            let c = frame.camera.transform.columns.3, f = cara.transform.columns.3
            distancia = simd_distance(SIMD3(c.x, c.y, c.z), SIMD3(f.x, f.y, f.z))
            let pose = cara.transform.inverse * frame.camera.transform
            if let ant = poseAnterior {
                let d = simd_distance(SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z),
                                      SIMD3(ant.columns.3.x, ant.columns.3.y, ant.columns.3.z))
                let z1 = SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
                let z0 = SIMD3(ant.columns.2.x, ant.columns.2.y, ant.columns.2.z)
                let ang = acos(max(-1, min(1, simd_dot(z1, z0))))
                rapido = d > 0.003 || ang > 0.025     // en ~1/60 s: ~18 cm/s o ~85°/s
            }
            poseAnterior = pose
        } else {
            poseAnterior = nil
        }

        if estado == .capturando, !guardando, !ocupado, !rapido, let cara,
           let prof = frame.capturedDepthData, frame.capturedDepthDataTimestamp != ultimaProfundidad,
           let d = distancia, d > 0.14, d < 0.42 {
            ultimaProfundidad = frame.capturedDepthDataTimestamp
            let res = frame.camera.imageResolution
            let muestra = FusionDentadura.Muestra(
                profundidad: prof,
                imagen: frame.capturedImage,
                intrinsecosImagen: frame.camera.intrinsics,
                anchoImagen: Int(res.width), altoImagen: Int(res.height),
                camaraACara: cara.transform.inverse * frame.camera.transform)
            let region = FusionDentadura.region(de: cara)
            ocupado = true
            let pedirVista = t - ultimaVista > 0.8
            if pedirVista { ultimaVista = t }
            cola.async { [weak self] in
                guard let self else { return }
                self.fusion.fijarRegionSiFalta(region)
                let r = self.fusion.procesar(muestra)
                let n = self.fusion.cantidad, c = self.fusion.cuadros
                let img = pedirVista ? self.fusion.vistaPrevia() : nil
                DispatchQueue.main.async {
                    self.ocupado = false
                    self.puntos = n
                    self.cuadros = c
                    if let img { self.vistaPrevia = img }
                    switch r {
                    case .integrado(_, let e):
                        self.avisoProceso = nil
                        if let e { self.errorICPmm = e * 1000 }
                    case .pocosPuntos:
                        self.avisoProceso = "No veo bien la boca: muestra más los dientes y acércate un poco."
                    case .alineacionDudosa:
                        self.avisoProceso = "Ese cuadro no encajó. Muévete más despacio."
                    }
                }
            }
        }

        if t - ultimaUI > 0.4 {
            ultimaUI = t
            distanciaCm = distancia.map { Int(($0 * 100).rounded()) }
            aviso = texto(cara: cara != nil, distancia: distancia, rapido: rapido)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        aviso = "Error de la cámara: \(error.localizedDescription)"
    }

    private func texto(cara: Bool, distancia: Float?, rapido: Bool) -> String {
        guard cara, let d = distancia else {
            return "No veo tu cara. Pon el iPhone de frente, a unos 25 cm."
        }
        if d > 0.42 { return "Acércate: estás a \(Int(d * 100)) cm (lo ideal es 20–30 cm)." }
        if d < 0.14 { return "Aléjate un poco: a menos de 15 cm el sensor no mide." }
        if rapido { return "Más despacio…" }
        switch estado {
        case .listo:
            return "Sonríe mostrando los dientes (mejor con separador de labios) y toca «Empezar»."
        case .pausado:
            return "En pausa. Puedes seguir o guardar."
        case .capturando:
            if let a = avisoProceso { return a }
            if cuadros < 25 { return "Quieto un momento de frente…" }
            return "Bien. Gira la cabeza MUY despacio a un lado y al otro, y sube y baja un poco la barbilla. No muevas la mandíbula."
        }
    }

    // MARK: - Guardar

    func guardar() {
        guard !guardando else { return }
        estado = .pausado
        guardando = true
        mensajeFinal = nil
        cola.async {
            let datos = self.fusion.puntosFinales()
            var urls: [URL] = []
            var errores: [String] = []
            let carpeta = Almacen.nuevaCarpeta(prefijo: "Dentadura")
            do {
                let malla = try MallaDentadura.construir(datos)
                let sup = carpeta.appendingPathComponent("dientes.stl")
                try MallaDentadura.guardarSTL(malla, en: sup); urls.append(sup)
                let sol = carpeta.appendingPathComponent("dientes_solido.stl")
                try MallaDentadura.guardarSTL(MallaDentadura.solido(malla), en: sol); urls.append(sol)
                let obj = carpeta.appendingPathComponent("dientes.obj")
                try MallaDentadura.guardarOBJ(malla, en: obj); urls.append(obj)
                let usdz = carpeta.appendingPathComponent("dientes.usdz")
                do {
                    try MallaDentadura.guardarUSDZ(malla, en: usdz)
                    if FileManager.default.fileExists(atPath: usdz.path) { urls.append(usdz) }
                } catch { errores.append("USDZ: \(error.localizedDescription)") }
            } catch {
                errores.append(error.localizedDescription)
            }
            if !datos.isEmpty {
                let ply = carpeta.appendingPathComponent("dientes_puntos.ply")
                do { try MallaDentadura.guardarPLY(datos, en: ply); urls.append(ply) }
                catch { errores.append(error.localizedDescription) }
            }
            if urls.isEmpty { try? FileManager.default.removeItem(at: carpeta) }
            DispatchQueue.main.async {
                self.guardando = false
                self.ultimosArchivos = urls
                if urls.isEmpty {
                    self.mensajeFinal = "No se guardó nada.\n" + errores.joined(separator: "\n")
                } else {
                    var m = "Guardado en «\(carpeta.lastPathComponent)»:\n"
                        + urls.map { $0.lastPathComponent }.joined(separator: "\n")
                        + "\n\nLos STL y el OBJ están en milímetros."
                    if !errores.isEmpty { m += "\n\nAvisos:\n" + errores.joined(separator: "\n") }
                    self.mensajeFinal = m
                }
            }
        }
    }
}

struct EscaneoDentaduraView: View {
    @StateObject private var control = ControladorDentadura()
    @State private var verAyuda = false
    @State private var verVisor = false

    var body: some View {
        ZStack {
            VistaCaraAR(control: control).ignoresSafeArea()

            VStack(spacing: 10) {
                Text(control.aviso)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .padding(10)
                    .frame(maxWidth: .infinity)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))

                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let d = control.distanciaCm {
                            Label("\(d) cm", systemImage: (20...30).contains(d) ? "checkmark.circle.fill" : "ruler")
                                .foregroundStyle((20...30).contains(d) ? .green : .yellow)
                        }
                        Label("\(control.puntos.formatted(.number.locale(Locale(identifier: "es")))) puntos",
                              systemImage: "circle.grid.3x3.fill")
                        Label("\(control.cuadros) cuadros", systemImage: "square.stack.3d.up")
                        if let e = control.errorICPmm {
                            Label(String(format: "encaje %.2f mm", e), systemImage: "scope")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .padding(8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))

                    Spacer()

                    if let img = control.vistaPrevia {
                        VStack(spacing: 2) {
                            Image(uiImage: img)
                                .resizable()
                                .interpolation(.none)
                                .scaledToFit()
                                .frame(width: 150, height: 130)
                                .background(Color.black.opacity(0.6))
                            Text("Lo escaneado").font(.caption2)
                        }
                        .padding(6)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                }

                Spacer()

                HStack(spacing: 12) {
                    Button {
                        control.alternarCaptura()
                    } label: {
                        Label(control.estado == .capturando ? "Pausar" : (control.estado == .listo ? "Empezar" : "Seguir"),
                              systemImage: control.estado == .capturando ? "pause.fill" : "record.circle")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(control.estado == .capturando ? .orange : .red)

                    Button {
                        control.reiniciar()
                    } label: {
                        Label("Borrar", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                .disabled(control.guardando)

                Button {
                    control.guardar()
                } label: {
                    Label(control.guardando ? "Creando malla…" : "Guardar escaneo", systemImage: "square.and.arrow.down")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(.borderedProminent)
                .disabled(control.guardando || control.cuadros < 10)
            }
            .padding()

            if control.guardando {
                ProgressView("Creando malla 3D…")
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .navigationTitle("Dentadura")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { verAyuda = true } label: { Label("Cómo escanear", systemImage: "questionmark.circle") }
                    Toggle("Afinar alineación (ICP)", isOn: $control.usarICP)
                    NavigationLink {
                        FotosAModeloView()
                    } label: {
                        Label("Crear desde mis fotos", systemImage: "photo.stack")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $verAyuda) { AyudaDentadura() }
        .alert("Escaneo", isPresented: Binding(get: { control.mensajeFinal != nil },
                                              set: { if !$0 { control.mensajeFinal = nil } })) {
            if control.ultimosArchivos.contains(where: Visor3DView.sePuedeVer) {
                Button("Ver en 3D") { verVisor = true }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(control.mensajeFinal ?? "")
        }
        .fullScreenCover(isPresented: $verVisor) {
            Visor3DView(archivos: control.ultimosArchivos)
        }
        .onAppear {
            if !UserDefaults.standard.bool(forKey: "ayudaDentaduraVista") {
                verAyuda = true
                UserDefaults.standard.set(true, forKey: "ayudaDentaduraVista")
            }
        }
        .onDisappear { control.pausarSesion() }
    }
}

private struct VistaCaraAR: UIViewRepresentable {
    let control: ControladorDentadura

    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(frame: .zero)
        v.automaticallyUpdatesLighting = false
        v.scene = SCNScene()
        control.conectar(v)
        return v
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

struct AyudaDentadura: View {
    @Environment(\.dismiss) private var cerrar

    var body: some View {
        NavigationStack {
            List {
                Section("Antes de empezar") {
                    Label("Usa buena luz pareja (de frente, sin sol directo).", systemImage: "lightbulb")
                    Label("Lo ideal es un separador de labios (abrebocas dental, se compra barato en farmacia o en línea). Sin él, sonríe bien amplio.", systemImage: "mouth")
                    Label("Muerde suave y NO muevas la mandíbula durante el escaneo: la app sigue tu cabeza, y si la mandíbula se mueve, los dientes de abajo salen dobles.", systemImage: "exclamationmark.triangle")
                }
                Section("Escaneo (30–60 segundos)") {
                    Label("Sostén el iPhone con la pantalla hacia ti, a 20–30 cm.", systemImage: "iphone")
                    Label("Toca «Empezar» y quédate quieto de frente un par de segundos.", systemImage: "record.circle")
                    Label("Gira la cabeza muy despacio a la izquierda y a la derecha, y sube y baja un poco la barbilla. Mira cómo se llena «Lo escaneado».", systemImage: "arrow.left.and.right")
                    Label("Otra persona también puede escanearte: que sostenga el iPhone con la cámara frontal hacia tu boca.", systemImage: "person.2")
                }
                Section("Qué esperar") {
                    Text("Sale la cara visible de los dientes (frente y algo de los lados). No se ven las muelas de atrás, la parte de adentro ni los espacios entre dientes. El detalle es de alrededor de 0,5–1 mm: sirve para ver, medir aproximado o imprimir un modelo, pero NO reemplaza un escáner intraoral ni un molde del dentista (alineadores, coronas, guardas a medida).")
                    Text("Para algo más preciso: pide al dentista un modelo de yeso y escanéalo con el modo «Objeto con textura».")
                }
                Section("Archivos que crea") {
                    Text("dientes.stl — superficie (mm)\ndientes_solido.stl — con grosor, para imprimir (mm)\ndientes.obj — malla (mm)\ndientes.usdz — para ver en AR (tamaño real)\ndientes_puntos.ply — puntos con color")
                        .font(.callout.monospaced())
                }
            }
            .navigationTitle("Cómo escanear")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { cerrar() } }
            }
        }
    }
}
