// Look manifest. Each look's fragment function in Shaders.metal is "fx_" + id.
// Photo looks read the wallpaper canvas; gen_* looks are procedural and ignore it.

struct Look {
    let id: String          // fragment function is "fx_" + id
    let name: String        // display name
    let category: String    // "Original", "Live", "Film & Photo", "Print & Art", "Retro", "Fun"
    let animated: Bool      // output changes over time; static looks are rendered once
    let captureScale: Double // photo looks: canvas texture size as a fraction of screen pixels.
                             // gen_* looks: render-target size as a fraction of screen pixels.
    let styles: [String]    // style variant names (u.style = index); [] if none
}

let allLooks: [Look] = [
    // Original
    Look(id: "none",              name: "Original",        category: "Original", animated: false, captureScale: 1.0, styles: []),

    // Live (procedural, animated)

    // Film & Photo (animated ones turn a still photo into a live wallpaper)
    Look(id: "rain_glass",        name: "Rain on Glass",   category: "Film & Photo", animated: true,  captureScale: 1.0,  styles: []),
    Look(id: "snow",              name: "Snowfall",        category: "Film & Photo", animated: true,  captureScale: 1.0,  styles: []),
    Look(id: "light_leak",        name: "Light Leak",      category: "Film & Photo", animated: true,  captureScale: 1.0,  styles: []),
    Look(id: "breathe",           name: "Breathing Glow",  category: "Film & Photo", animated: true,  captureScale: 0.5,  styles: []),
    Look(id: "old_film",          name: "Old Film",        category: "Film & Photo", animated: true,  captureScale: 1.0,  styles: []),
    Look(id: "film_grain",        name: "Film Grain",      category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "cinematic",         name: "Cinematic",       category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "sepia",             name: "Sepia",           category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "polaroid",          name: "Polaroid",        category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "cyanotype",         name: "Cyanotype",       category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "toy_camera",        name: "Toy Camera",      category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "dreamy_glow",       name: "Dreamy Glow",     category: "Film & Photo", animated: false, captureScale: 0.5,  styles: []),
    Look(id: "rgb_split",         name: "RGB Split",       category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "anaglyph",          name: "Anaglyph 3D",     category: "Film & Photo", animated: false, captureScale: 1.0,  styles: []),
    Look(id: "night_vision",      name: "Night Vision",    category: "Film & Photo", animated: false, captureScale: 0.5,  styles: []),
    Look(id: "thermal",           name: "Thermal",         category: "Film & Photo", animated: false, captureScale: 0.25, styles: []),

    // Print & Art
    Look(id: "halftone",          name: "Halftone",        category: "Print & Art", animated: false, captureScale: 0.5,  styles: ["Round", "Line", "Square", "Diamond"]),
    Look(id: "newspaper",         name: "Newspaper",       category: "Print & Art", animated: false, captureScale: 0.5,  styles: []),
    Look(id: "riso",              name: "Risograph",       category: "Print & Art", animated: false, captureScale: 0.5,  styles: []),
    Look(id: "duotone",           name: "Duotone",         category: "Print & Art", animated: false, captureScale: 1.0,  styles: ["Blue & Pink", "Purple & Gold", "Forest & Mint", "Navy & Coral"]),
    Look(id: "pencil",            name: "Pencil",          category: "Print & Art", animated: false, captureScale: 0.5,  styles: []),
    Look(id: "ink_sketch",        name: "Ink Sketch",      category: "Print & Art", animated: false, captureScale: 0.5,  styles: []),
    Look(id: "blueprint",         name: "Blueprint",       category: "Print & Art", animated: false, captureScale: 0.5,  styles: []),
    Look(id: "ascii",             name: "ASCII",           category: "Print & Art", animated: false, captureScale: 0.25, styles: ["Terminal", "Paper", "Color"]),

    // Retro
    Look(id: "crt",               name: "CRT",             category: "Retro", animated: false, captureScale: 0.5,   styles: []),
    Look(id: "pvm",               name: "PVM Monitor",     category: "Retro", animated: false, captureScale: 0.5,   styles: []),
    Look(id: "green_phosphor",    name: "Green Phosphor",  category: "Retro", animated: false, captureScale: 0.5,   styles: []),
    Look(id: "amber",             name: "Amber Terminal",  category: "Retro", animated: false, captureScale: 0.5,   styles: []),
    Look(id: "composite",         name: "Composite",       category: "Retro", animated: false, captureScale: 0.5,   styles: []),
    Look(id: "vhs",               name: "VHS",             category: "Retro", animated: true,  captureScale: 0.5,   styles: []),
    Look(id: "mac1bit",           name: "1-Bit Mac",       category: "Retro", animated: false, captureScale: 0.5,   styles: ["Bayer", "Noise"]),
    Look(id: "gameboy",           name: "Game Boy",        category: "Retro", animated: false, captureScale: 0.25,  styles: []),
    Look(id: "cga",               name: "CGA",             category: "Retro", animated: false, captureScale: 0.25,  styles: []),
    Look(id: "sixteen_bit",       name: "16-Bit",          category: "Retro", animated: false, captureScale: 0.25,  styles: []),
    Look(id: "pixelate",          name: "Pixelate",        category: "Retro", animated: false, captureScale: 0.25,  styles: []),
    Look(id: "led_wall",          name: "LED Wall",        category: "Retro", animated: false, captureScale: 0.125, styles: []),

    // Fun
    Look(id: "glitch",            name: "Glitch",          category: "Fun", animated: true, captureScale: 0.5,  styles: []),
    Look(id: "tv_static",         name: "TV Static",       category: "Fun", animated: true, captureScale: 0.25, styles: []),
]
