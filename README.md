# Escáner 3D (LiDAR para iPhone)

App nativa para iPhone (Swift + ARKit + RealityKit) que usa el sensor **LiDAR** para escanear en 3D.

## Qué hace

| Modo | Cómo funciona | Archivos que crea |
|---|---|---|
| **Espacio / habitación** | ARKit reconstruye una malla en vivo con el LiDAR (se ve dibujada sobre la cámara). Al mismo tiempo junta una nube de puntos con el color de la cámara. | `malla.obj`, `malla.usdz`, `malla.stl`, `nube_puntos.ply` |
| **Objeto con textura** | Object Capture de Apple: detectas el objeto, lo rodeas y el iPhone toma fotos solo. Luego el propio iPhone crea un modelo realista. | `modelo.usdz` (con textura) |
| **Dentadura** | Cámara frontal **TrueDepth** (la de Face ID). Sigue tu cabeza, une ~15 mapas de profundidad por segundo en coordenadas de la cara, los afina con ICP y promedia en vóxeles de 0,35 mm. Luego "desenrolla" la arcada sobre un cilindro y arma la malla. | `dientes.stl` (mm), `dientes_solido.stl` (con grosor, para imprimir), `dientes.obj` (mm), `dientes.usdz`, `dientes_puntos.ply` |
| **Modelo desde mis fotos** | Toma automática (una foto cada ~0,7 s, se salta las movidas; cámara trasera con macro automático o frontal) o eliges fotos ya tomadas (Fotos o Archivos) y `PhotogrammetrySession` crea el modelo en el iPhone (calidad *reduced*, la única que Apple permite en iOS). Opción de separar el fondo y sensibilidad alta para superficies lisas. | `modelo.usdz` (con textura), `modelo.obj`, `modelo.stl` (escala aproximada) |
| **Mis escaneos** | Ver en 3D y en realidad aumentada (Quick Look), compartir o borrar. Los archivos también están en *Archivos › En mi iPhone › Escáner 3D › Escaneos*. | |

- La malla del modo Espacio es gris (sin textura): sirve para medir, planos, Blender, impresión 3D.
- Para algo con colores reales: la nube de puntos `.ply` (MeshLab, CloudCompare, Blender) o el modo Objeto.

### ¿Por qué la dentadura no usa el LiDAR?

El LiDAR de atrás mide desde ~25 cm con una rejilla de 256x192 puntos: cada punto cubre varios milímetros, los dientes
salen como una mancha. La TrueDepth de adelante está hecha para medir caras de cerca (20–30 cm) con mucho más detalle,
y además te ves en la pantalla. Precisión esperable: ~0,5–1 mm, solo la cara visible de los dientes (frente y lados).
**No es un escáner intraoral**: no sirve para alineadores, coronas ni guardas a medida. Para eso, un modelo de yeso del
dentista escaneado con el modo *Objeto*.

## Requisitos

- Modos Espacio y Objeto: iPhone **con LiDAR** (iPhone 12 Pro / Pro Max o más nuevo, solo modelos Pro), o iPad Pro 2020+.
- Modo Dentadura: cualquier iPhone con **Face ID** (iPhone X o más nuevo).
- iOS 17 o más nuevo.

## Cómo se compila

GitHub Actions (`.github/workflows/ios.yml`) usa una Mac de GitHub, genera el proyecto con XcodeGen y compila
un **.ipa sin firmar**. Sale en *Actions › artifact `EscaneoLidar-ipa`* y en *Releases*.

## Cómo instalarlo en el iPhone (sin Mac)

Apple no deja instalar un .ipa sin firmarlo. Con una cuenta de Apple normal (gratis) se puede firmar desde Windows:

1. Instalar **Sideloadly** (sideloadly.io) en la PC con Windows, junto con iTunes e iCloud *de la web de Apple* (no los de Microsoft Store).
2. Conectar el iPhone por cable, abrir Sideloadly, arrastrar `EscaneoLidar.ipa`, poner tu Apple ID y darle *Start*.
3. En el iPhone: *Ajustes › Privacidad y seguridad › Modo de desarrollador* → activar (pide reiniciar).
4. *Ajustes › General › VPN y gestión de dispositivos* → confiar en tu Apple ID.

Con Apple ID gratis la app dura **7 días**; después se vuelve a instalar igual con Sideloadly (los escaneos guardados se conservan si no la borras).
Con la cuenta de desarrollador de Apple (99 USD/año) dura 1 año y se puede usar TestFlight.

## Con una Mac (opcional)

```bash
brew install xcodegen
xcodegen generate
open EscaneoLidar.xcodeproj
```
Elegir tu equipo en *Signing & Capabilities* y darle Run con el iPhone conectado.
