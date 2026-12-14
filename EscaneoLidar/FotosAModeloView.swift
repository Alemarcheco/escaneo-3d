import SwiftUI
import PhotosUI
import RealityKit
import ModelIO
import UniformTypeIdentifiers

/// Crea un modelo 3D a partir de fotos que el usuario ya tomó (fotogrametría de Apple en el iPhone).
/// Pensado para la dentadura, pero sirve para cualquier cosa.
@MainActor
final class ModeloFotos: ObservableObject {
    enum Fase: Equatable {
        case eligiendo
        case copiando(Int, Int)
        case reconstruyendo(Double)
        case terminado([URL])
        case error(String)
    }

    @Published var fase: Fase = .eligiendo
    @Published var cantidadFotos = 0
    @Published var separarFondo = false
    @Published var sensibilidadAlta = true

    private var carpetaFotos = Almacen.carpetaTemporal("FotosPropias")
    private var tarea: Task<Void, Never>?
    private var sesion: PhotogrammetrySession?

    static var soportado: Bool { PhotogrammetrySession.isSupported }

    func borrarFotos() {
        cancelar()
        carpetaFotos = Almacen.carpetaTemporal("FotosPropias")
        cantidadFotos = 0
        fase = .eligiendo
    }

    func cancelar() {
        tarea?.cancel()
        sesion?.cancel()
        sesion = nil
        if case .reconstruyendo = fase { fase = .eligiendo }
        if case .copiando = fase { fase = .eligiendo }
    }

    /// Fotos de la galería. Se copian tal cual (HEIC/JPEG con sus datos EXIF de la cámara).
    func agregar(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let carpeta = carpetaFotos
        tarea = Task {
            var hechas = 0
            for item in items {
                if Task.isCancelled { break }
                fase = .copiando(hechas, items.count)
                guard let datos = try? await item.loadTransferable(type: Data.self) else { continue }
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let url = carpeta.appendingPathComponent("foto_\(UUID().uuidString.prefix(8)).\(ext)")
                if (try? datos.write(to: url)) != nil { hechas += 1 }
            }
            contar()
            fase = .eligiendo
        }
    }

    /// Foto tomada por la captura automática.
    func agregar(datos: Data, ext: String) {
        let url = carpetaFotos.appendingPathComponent("auto_\(String(format: "%04d", cantidadFotos))_\(UUID().uuidString.prefix(6)).\(ext)")
        if (try? datos.write(to: url)) != nil { cantidadFotos += 1 }
    }

    /// Fotos desde la app Archivos (por ejemplo, pasadas desde la PC o tomadas con otra cámara).
    func agregar(archivos: [URL]) {
        for u in archivos {
            let acceso = u.startAccessingSecurityScopedResource()
            defer { if acceso { u.stopAccessingSecurityScopedResource() } }
            let destino = carpetaFotos.appendingPathComponent("archivo_\(UUID().uuidString.prefix(8))_\(u.lastPathComponent)")
            try? FileManager.default.copyItem(at: u, to: destino)
        }
        contar()
    }

    private func contar() {
        cantidadFotos = ((try? FileManager.default.contentsOfDirectory(atPath: carpetaFotos.path)) ?? []).count
    }

    func crearModelo() {
        guard cantidadFotos >= 10 else {
            fase = .error("Se necesitan al menos 10 fotos (mejor 30–80).")
            return
        }
        guard ModeloFotos.soportado else {
            fase = .error("Este iPhone no puede crear modelos con fotos. Apple lo permite solo en iPhone con LiDAR (12 Pro o más nuevo, modelos Pro) con iOS 17+.")
            return
        }
        fase = .reconstruyendo(0)
        let fotos = carpetaFotos
        let destinoCarpeta = Almacen.nuevaCarpeta(prefijo: "Fotos")
        let usdz = destinoCarpeta.appendingPathComponent("modelo.usdz")
        let separar = separarFondo, alta = sensibilidadAlta

        tarea = Task { [weak self] in
            do {
                var config = PhotogrammetrySession.Configuration()
                config.isObjectMaskingEnabled = separar
                config.featureSensitivity = alta ? .high : .normal
                config.sampleOrdering = .unordered
                let s = try PhotogrammetrySession(input: fotos, configuration: config)
                self?.sesion = s
                try s.process(requests: [.modelFile(url: usdz)])
                for try await salida in s.outputs {
                    switch salida {
                    case .requestProgress(_, let f):
                        self?.fase = .reconstruyendo(f)
                    case .requestError(_, let e):
                        self?.fase = .error("No se pudo crear el modelo: \(e.localizedDescription)\n\nPrueba con más fotos, más superpuestas entre sí y con buena luz.")
                    case .processingComplete:
                        if FileManager.default.fileExists(atPath: usdz.path) {
                            let extras = await Task.detached { ModeloFotos.exportarExtras(usdz) }.value
                            self?.fase = .terminado([usdz] + extras)
                        } else if case .reconstruyendo = self?.fase {
                            self?.fase = .error("La reconstrucción terminó sin crear el modelo. Las fotos no encajaron entre sí: toma más, con más superposición.")
                        }
                    case .invalidSample(let id, let motivo):
                        print("Foto \(id) inválida: \(motivo)")
                    default:
                        break
                    }
                }
            } catch {
                self?.fase = .error("No se pudo crear el modelo: \(error.localizedDescription)")
            }
            self?.sesion = nil
            if let self, case .terminado = self.fase {} else {
                try? FileManager.default.removeItem(at: destinoCarpeta)
            }
        }
    }

    /// Copias en OBJ y STL para Blender / impresión 3D (sin escala real garantizada).
    nonisolated static func exportarExtras(_ usdz: URL) -> [URL] {
        let asset = MDLAsset(url: usdz)
        var hechos: [URL] = []
        for ext in ["obj", "stl"] where MDLAsset.canExportFileExtension(ext) {
            let u = usdz.deletingLastPathComponent().appendingPathComponent("modelo.\(ext)")
            if (try? asset.export(to: u)) != nil { hechos.append(u) }
        }
        return hechos
    }
}

struct FotosAModeloView: View {
    @StateObject private var modelo = ModeloFotos()
    @State private var seleccion: [PhotosPickerItem] = []
    @State private var importar = false
    @State private var visor: [URL]?
    @State private var verCaptura = false

    var body: some View {
        List {
            Section {
                Text("Toca «Tomar fotos automáticamente» y muévete despacio alrededor de los dientes: la app toma una foto cada momento. También puedes elegir fotos que ya tomaste. Luego el iPhone las une en un modelo 3D con textura.")
                    .font(.callout)
            }

            Section("1. Fotos (\(modelo.cantidadFotos))") {
                Button {
                    verCaptura = true
                } label: {
                    Label("Tomar fotos automáticamente", systemImage: "camera.badge.clock")
                        .font(.headline)
                }
                PhotosPicker(selection: $seleccion, maxSelectionCount: 300, matching: .images) {
                    Label("Elegir de Fotos", systemImage: "photo.on.rectangle.angled")
                }
                Button {
                    importar = true
                } label: {
                    Label("Elegir de Archivos", systemImage: "folder")
                }
                if modelo.cantidadFotos > 0 {
                    Button("Quitar todas las fotos", role: .destructive) { modelo.borrarFotos() }
                }
                if case .copiando(let a, let b) = modelo.fase {
                    ProgressView("Copiando fotos… \(a)/\(b)", value: Double(a), total: Double(max(b, 1)))
                }
            }

            Section {
                Toggle("Separar el objeto del fondo", isOn: $modelo.separarFondo)
                Toggle("Más sensible (superficies lisas como dientes)", isOn: $modelo.sensibilidadAlta)
            } header: {
                Text("2. Opciones")
            } footer: {
                Text("Para una boca, deja «Separar del fondo» apagado. Para un modelo de yeso sobre una mesa, enciéndelo.")
            }

            Section("3. Crear") {
                switch modelo.fase {
                case .reconstruyendo(let f):
                    ProgressView("Creando modelo… \(Int(f * 100)) %. Puede tardar varios minutos; no cierres la app.", value: f)
                    Button("Cancelar", role: .destructive) { modelo.cancelar() }
                case .terminado(let urls):
                    Label("¡Listo! Está en Mis escaneos.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Button { visor = urls } label: { Label("Ver en 3D", systemImage: "cube.fill") }
                    Button("Crear otro") { modelo.borrarFotos() }
                case .error(let m):
                    Text(m).foregroundStyle(.red)
                    Button("Intentar de nuevo") { modelo.crearModelo() }
                default:
                    Button {
                        modelo.crearModelo()
                    } label: {
                        Label("Crear modelo 3D", systemImage: "wand.and.stars")
                    }
                    .disabled(modelo.cantidadFotos < 10)
                }
            }

            Section("Cómo tomar las fotos de los dientes") {
                Label("30 a 80 fotos. Cada foto debe compartir más o menos el 70 % con la anterior.", systemImage: "square.on.square")
                Label("Muévete tú alrededor de la boca en arco (de un lado al otro, desde arriba, de frente y desde abajo). Que la persona no se mueva.", systemImage: "arrow.triangle.2.circlepath")
                Label("Luz pareja y fuerte, sin flash directo ni reflejos. Usa un separador de labios y seca los dientes (la saliva brilla y confunde).", systemImage: "sun.max")
                Label("Bien enfocadas: toca la pantalla para enfocar en los dientes; nada de zoom digital ni modo retrato.", systemImage: "camera.metering.center.weighted")
                Label("Las fotos de un modelo de yeso del dentista salen mucho mejor que las de la boca.", systemImage: "lightbulb")
            }

            Section("Qué esperar") {
                Text("Apple en el iPhone solo crea modelos de calidad «reducida» (hasta ~50 mil triángulos). Los dientes son lisos y brillosos, lo más difícil para la fotogrametría: puede salir con huecos o deformado. El tamaño en milímetros no es exacto (las fotos no traen medida); en Blender o Meshmixer se escala midiendo un diente. Sirve para ver y para modelos aproximados, no para uso clínico.")
                    .font(.footnote)
            }
        }
        .navigationTitle("Modelo desde mis fotos")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: seleccion) { _, nuevos in
            modelo.agregar(nuevos)
            seleccion = []
        }
        .fileImporter(isPresented: $importar, allowedContentTypes: [.image], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { modelo.agregar(archivos: urls) }
        }
        .fullScreenCover(isPresented: Binding(get: { visor != nil }, set: { if !$0 { visor = nil } })) {
            if let v = visor { Visor3DView(archivos: v) }
        }
        .fullScreenCover(isPresented: $verCaptura) {
            CapturaAutomaticaView(modelo: modelo)
        }
    }
}
