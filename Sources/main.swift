import Cocoa

let app = NSApplication.shared
app.setActivationPolicy(.regular)

// Point the Vulkan loader at the bundled MoltenVK ICD manifest. The JSON's
// library_path is relative to its own directory, so it resolves to the
// libMoltenVK.dylib bundled in Contents/Frameworks. Set before app.run() so
// libvulkan picks it up at first Vulkan init (mpv → libplacebo → Vulkan).
let icdPath = (Bundle.main.bundlePath as NSString)
    .appendingPathComponent("Contents/Resources/vulkan/icd.d/MoltenVK_icd.json")
setenv("VK_ICD_FILENAMES", icdPath, 1)

let delegate = AppDelegate()
app.delegate = delegate
app.run()