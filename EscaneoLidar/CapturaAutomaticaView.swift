import SwiftUI
import AVFoundation
import CoreMotion

/// Toma fotos solas cada ~0,7 s mientras te mueves alrededor de la boca (o de cualquier objeto).
/// Se salta la foto si el iPhone se está moviendo rápido (saldría movida).
/// Las fotos van a la misma carpeta que «Modelo desde mis fotos».
final class CapturadorAutomatico: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    enum Camara: String, CaseIterable, Identifiable {
        case trasera = "Trasera (otra persona sostiene)"
        case frontal = "Frontal (tú te ves)"
        var id: String { rawValue }
    }

    @Published var capturando = false
    @Published var tomadas = 0
    @Published var aviso = "Prepara la boca y toca «Empezar»."
    @Published var camara: Camara = .trasera { didSet { if camara != oldValue { configurar() } } }
    @Published var intervalo: Double = 0.7
    @Published var sinPermiso = false

    let sesion = AVCaptureSession()
    private let salida = AVCapturePhotoOutput()
    private let cola = DispatchQueue(label: "captura.automatica")
    private let movimiento = CMMotionManager()
    private var temporizador: Timer?
    private var enCurso = false
    private var ultimaFoto = Date.distantPast
    private var usandoHEVC = false
    var alGuardar: ((Data, String) -> Void)?

    func arrancar() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configurar()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.configurar() : (self.sinPermiso = true) }
            }
        default: sinPermiso = true
        }
        if movimiento.isGyroAvailable {
            movimiento.gyroUpdateInterval = 1.0 / 30
            movimiento.startGyroUpdates()
        }
        temporizador = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tic() }
    }

    func detener() {
        capturando = false
        temporizador?.invalidate()
        temporizador = nil
        movimiento.stopGyroUpdates()
        cola.async { if self.sesion.isRunning { self.sesion.stopRunning() } }
    }

    private func dispositivo() -> AVCaptureDevice? {
        switch camara {
        case .trasera:
            // Las cámaras "virtuales" cambian solas a macro (ultra gran angular) cuando estás muy cerca.
            for tipo: AVCaptureDevice.DeviceType in [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera] {
                if let d = AVCaptureDevice.default(tipo, for: .video, position: .back) { return d }
            }
            return nil
        case .frontal:
            return AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    private func configurar() {
        let camaraElegida = dispositivo()
        let frontal = camara == .frontal
        cola.async {
            let s = self.sesion
            s.beginConfiguration()
            s.sessionPreset = .photo
            for e in s.inputs { s.removeInput(e) }
            if let d = camaraElegida, let entrada = try? AVCaptureDeviceInput(device: d), s.canAddInput(entrada) {
                s.addInput(entrada)
                if (try? d.lockForConfiguration()) != nil {
                    if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                    if d.isAutoFocusRangeRestrictionSupported { d.autoFocusRangeRestriction = .near }
                    if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                    d.unlockForConfiguration()
                }
            }
            if !s.outputs.contains(self.salida), s.canAddOutput(self.salida) { s.addOutput(self.salida) }
            self.salida.maxPhotoQualityPrioritization = .balanced
            // Si la cámara da profundidad, va dentro del HEIC y ayuda a la fotogrametría con la escala.
            // (Solo en la frontal: en la trasera podría impedir el cambio automático a macro.)
            self.salida.isDepthDataDeliveryEnabled = frontal && self.salida.isDepthDataDeliverySupported
            s.commitConfiguration()
            if !s.isRunning { s.startRunning() }
        }
    }

    func alternar() {
        capturando.toggle()
        aviso = capturando ? "Muévete despacio en arco alrededor de la boca." : "En pausa."
    }

    private func tic() {
        guard capturando, !enCurso, Date().timeIntervalSince(ultimaFoto) >= intervalo else { return }
        if let g = movimiento.gyroData?.rotationRate {
            let rapidez = (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot()
            if rapidez > 0.7 {
                aviso = "Más despacio: la foto saldría movida."
                return
            }
        }
        aviso = "Muévete despacio en arco alrededor de la boca."
        enCurso = true
        ultimaFoto = Date()
        let ajustes: AVCapturePhotoSettings
        usandoHEVC = salida.availablePhotoCodecTypes.contains(.hevc)
        if usandoHEVC {
            ajustes = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            ajustes = AVCapturePhotoSettings()
        }
        ajustes.photoQualityPrioritization = .balanced
        ajustes.isDepthDataDeliveryEnabled = salida.isDepthDataDeliveryEnabled
        ajustes.embedsDepthDataInPhoto = salida.isDepthDataDeliveryEnabled
        ajustes.flashMode = .off
        cola.async { self.salida.capturePhoto(with: ajustes, delegate: self) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let datos = error == nil ? photo.fileDataRepresentation() : nil
        DispatchQueue.main.async {
            let ext = self.usandoHEVC ? "heic" : "jpg"
            self.enCurso = false
            guard let datos else { return }
            self.alGuardar?(datos, ext)
            self.tomadas += 1
        }
    }
}

private final class VistaPreviaCamara: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var capa: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

private struct PreviaCamara: UIViewRepresentable {
    let sesion: AVCaptureSession
    func makeUIView(context: Context) -> VistaPreviaCamara {
        let v = VistaPreviaCamara()
        v.capa.session = sesion
        v.capa.videoGravity = .resizeAspectFill
        return v
    }
    func updateUIView(_ uiView: VistaPreviaCamara, context: Context) {}
}

struct CapturaAutomaticaView: View {
    @ObservedObject var modelo: ModeloFotos
    @StateObject private var cap = CapturadorAutomatico()
    @Environment(\.dismiss) private var cerrar

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PreviaCamara(sesion: cap.sesion).ignoresSafeArea()

            VStack(spacing: 10) {
                HStack {
                    Button("Listo") { cap.detener(); cerrar() }
                        .buttonStyle(.borderedProminent)
                    Spacer()
                    Text("\(modelo.cantidadFotos) fotos")
                        .font(.headline.monospacedDigit())
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                Text(cap.aviso)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .padding(10)
                    .frame(maxWidth: .infinity)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))

                Spacer()

                if !cap.capturando {
                    Picker("Cámara", selection: $cap.camara) {
                        ForEach(CapturadorAutomatico.Camara.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading) {
                        Text(String(format: "Una foto cada %.1f s", cap.intervalo)).font(.caption)
                        Slider(value: $cap.intervalo, in: 0.4...2.0, step: 0.1)
                    }
                    .padding(8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    cap.alternar()
                } label: {
                    Label(cap.capturando ? "Pausar" : "Empezar", systemImage: cap.capturando ? "pause.fill" : "record.circle")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(.borderedProminent)
                .tint(cap.capturando ? .orange : .red)
            }
            .padding()

            if cap.sinPermiso {
                Text("Sin permiso de cámara. Actívalo en Ajustes › Escáner 3D › Cámara.")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onAppear {
            cap.alGuardar = { [weak modelo] datos, ext in modelo?.agregar(datos: datos, ext: ext) }
            cap.arrancar()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            cap.detener()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
