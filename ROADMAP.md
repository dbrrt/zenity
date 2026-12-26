# Roadmap

Work is split into waves. Each wave ships one outcome with automated checks, and is committed only
when `zig build test` passes. Waves that change what the browser draws must also pass
`zig build web-check`, which compares it with the CPU renderer.

A wave may change the API of an earlier one until version 1.0.

| Wave | Outcome | Done |
|---|---|---|
| 001 | Render a lit scene to an image on the CPU | yes |
| 002 | Draw the same scene in a browser with WebGPU, benchmarked against three.js | yes |
| 003 | Roadmap and continuous integration | yes |
| **Geometry** | | |
| 004 | Matrix inverses and decomposition, quaternion interpolation, Euler angles | yes |
| 005 | Boxes, spheres, planes, rays and frustums, with intersection tests | yes |
| 006 | Objects outside the view are skipped | yes |
| 007 | A general WebGPU bridge, so that new GPU features need no new JavaScript | yes |
| 008 | Sphere, cylinder, cone, torus and capsule meshes | yes |
| 009 | Mesh tools: compute normals, merge, transform, weld | yes |
| 010 | Orthographic camera | yes |
| 011 | Scene graph with parent and child transforms | yes |
| **Materials and lights** | | |
| 012 | Textures on the CPU: coordinates, filtering, wrapping | yes |
| 013 | Textures in the browser | yes |
| 014 | Mipmaps | yes |
| 015 | PNG decoding | yes |
| 016 | Vertex colours | yes |
| 017 | Unlit and emissive materials | yes |
| 018 | Double-sided and cutout materials | yes |
| 019 | Transparency | yes |
| 020 | Physically based metallic-roughness shading | yes |
| 021 | Normal maps | yes |
| 022 | Point lights | yes |
| 023 | Spot lights | yes |
| 024 | Sky and ground ambient light | yes |
| 025 | Fog | yes |
| 026 | Shadows from directional lights | yes |
| 027 | Soft shadow edges | yes |
| 028 | Shadows from spot lights | yes |
| 029 | Sky backgrounds from panoramic images | yes |
| 030 | Ambient light from panoramic images | yes |
| 031 | Reflections of panoramic images | yes |
| **Image quality and drawing aids** | | |
| 032 | Antialiasing | yes |
| 033 | High dynamic range, exposure and tone mapping | yes |
| 034 | Bloom | yes |
| 035 | Colour grading and vignette | yes |
| 036 | Toon shading | yes |
| 037 | Lines with a width in pixels | yes |
| 038 | Billboards | yes |
| 039 | Debug drawing: boxes, axes, grids, spheres | yes |
| 040 | Wireframes | yes |
| **Assets** | | |
| 041 | OBJ models | yes |
| 042 | OBJ materials | yes |
| 043 | glTF and GLB geometry | yes |
| 044 | glTF materials and textures | yes |
| 045 | JPEG decoding | yes |
| 046 | glTF scenes, cameras and lights | yes |
| 047 | STL models | yes |
| 048 | PLY models | yes |
| 049 | GLB export | yes |
| 050 | Radiance HDR images | yes |
| **Animation** | | |
| 051 | Keyframe tracks | yes |
| 052 | Clips that animate a scene graph | yes |
| 053 | Skinned meshes | yes |
| 054 | glTF animations and skins | yes |
| 055 | Morph targets | yes |
| 056 | Blending between clips | yes |
| 057 | Easing and tweens | yes |
| 058 | Inverse kinematics | yes |
| **Interaction** | | |
| 059 | Keyboard and mouse in the browser | yes |
| 060 | Touch and gamepads | yes |
| 061 | Orbit camera | yes |
| 062 | Fly camera | yes |
| 063 | Picking objects under the pointer | yes |
| 064 | Fast ray casts against large meshes | yes |
| 065 | Fast ray casts and queries over many objects | yes |
| 066 | Text in a built-in font | yes |
| 067 | TrueType font reading | yes |
| 068 | TrueType text | yes |
| 069 | Buttons, sliders and labels over the scene | yes |
| **Physics** | | |
| 070 | Rigid body motion | yes |
| 071 | Broad phase: find pairs that may touch | yes |
| 072 | Contacts between spheres, boxes and capsules | yes |
| 073 | Contact response with friction and bounce | yes |
| 074 | Stable stacks and sleeping bodies | yes |
| 075 | Convex hull shapes | yes |
| 076 | Joints | yes |
| 077 | Ray casts and overlap queries | yes |
| 078 | Triggers, layers and contact events | yes |
| 079 | Character controller | yes |
| **Generated content** | | |
| 080 | Noise | yes |
| 081 | Terrain from heights | yes |
| 082 | Particles | yes |
| 083 | Curves | yes |
| 084 | Tubes, extrusions and lathes | yes |
| 085 | Polygon triangulation | yes |
| 086 | Surfaces from distance fields | yes |
| 087 | Path finding | yes |
| **Performance** | | |
| 088 | Level of detail | yes |
| 089 | Mesh simplification | yes |
| 090 | Vertex cache optimisation | yes |
| 091 | CPU rendering on several threads | yes |
| **Audio** | | |
| 092 | WAV files and a mixer | yes |
| 093 | Positional audio | yes |
| 094 | Audio in the browser | yes |
| **Desktop** | | |
| 095 | X11 windows showing the CPU renderer | yes |
| 096 | X11 keyboard and mouse | yes |
| **Release** | | |
| 097 | Command to inspect, convert and render models | yes |
| 098 | Scene files | yes |
| 099 | Fuzzing of every decoder | yes |
| 100 | New benchmark run, documentation, version 0.1.0 | yes |
| **Loose ends** | | |
| 101 | Occlusion textures, also from glTF | yes |
| 102 | JPEG orientation tags | yes |
| 103 | Sparse accessors in glTF | yes |
| 104 | TGA, BMP and QOI images | yes |
| 105 | Specular strength and index of refraction, also from glTF | yes |
| **Speed in the browser** | | |
| 106 | Smaller instances, so that less is uploaded each frame | yes |
| 107 | Only changed instances are uploaded | yes |
| 108 | Skinning and morphing on the GPU | yes |
| 109 | Culling on the GPU | yes |
| 110 | Particles on the GPU | yes |
| 111 | A benchmark of large meshes, textures and shadows against three.js | |
| **Lights and shadows** | | |
| 112 | Shadows from point lights in every direction | yes |
| 113 | Shadow cascades for large outdoor scenes | yes |
| 114 | Shadows that get softer with distance | yes |
| 115 | Rectangular area lights | yes |
| 116 | Pictures projected by spot lights | yes |
| 117 | Hundreds of lights, sorted into parts of the view | yes |
| 118 | Procedural sky with sun and time of day | yes |
| 119 | Fog that thins with height and glows around lights | yes |
| 120 | Ambient light from probes placed in the scene | yes |
| **Materials** | | |
| 121 | Clear coat | |
| 122 | Sheen for cloth | |
| 123 | Glass: transmission and refraction | |
| 124 | Thin films and anisotropic highlights | |
| 125 | Relief from height textures | |
| 126 | Triplanar textures for surfaces without coordinates | |
| 127 | Decals | |
| 128 | Water | |
| **Picture effects** | | |
| 129 | Ambient occlusion in screen space | |
| 130 | Depth of field | |
| 131 | Motion blur | |
| 132 | Outlines around chosen objects | |
| 133 | Exposure that adapts to the scene | |
| 134 | Colour lookup tables | |
| 135 | Film grain, colour fringes and lens distortion | |
| 136 | Antialiasing over time | |
| **Path tracing** | | |
| 137 | A path tracer on the CPU for matt surfaces and sky light | yes |
| 138 | Physical materials and glass in the path tracer | yes |
| 139 | Direct sampling of lights and panoramas | yes |
| 140 | Noise removal | yes |
| 141 | Path tracing from the command and scene files | yes |
| 142 | Lightmaps baked with the path tracer | |
| **Geometry** | | |
| 143 | Convex hulls and splitting of concave meshes | |
| 144 | Cutting meshes with a plane | |
| 145 | Union, difference and intersection of solids | |
| 146 | Subdivision surfaces | |
| 147 | Bevelled boxes and rounded edges | |
| 148 | Texture coordinates for any mesh | |
| 149 | Text as solid meshes | |
| 150 | Even remeshing | |
| **Text and interface** | | |
| 151 | OpenType fonts with PostScript outlines | |
| 152 | Kerning and ligatures from OpenType tables | |
| 153 | Right-to-left and Arabic text | |
| 154 | Sharp text at any size from distance fields | |
| 155 | Layout of rows, columns and scrolling areas | |
| 156 | Text editing with selection and clipboard | |
| 157 | Menus, tabs, tables and colour pickers | |
| 158 | Charts and timelines | |
| **Animation** | | |
| 159 | State machines for clips | |
| 160 | Blend spaces | |
| 161 | Motion taken from the root bone | |
| 162 | Moving clips from one skeleton to another | |
| 163 | Bones that swing: hair, tails and clothing | |
| 164 | Ragdolls | |
| **Physics** | | |
| 165 | Cylinders, cones and bodies of several shapes | |
| 166 | Fast bodies do not pass through thin walls | |
| 167 | Motors, limits and springs on joints | |
| 168 | Vehicles | |
| 169 | Ropes and cloth | |
| 170 | Floating in water | |
| 171 | Breaking objects | |
| 172 | Physics on several threads | |
| **Worlds and games** | | |
| 173 | A game loop with fixed steps, timers and events | |
| 174 | Entities and components | |
| 175 | Saving and loading the state of a world | |
| 176 | Behaviour trees | |
| 177 | Flocks, steering and avoiding each other | |
| 178 | Terrain in levels of detail that load around the camera | |
| 179 | Grass and scattered objects | |
| 180 | Trees and plants from rules | |
| 181 | Eroded landscapes, rivers and caves | |
| **Sound** | | |
| 182 | FLAC files | |
| 183 | Ogg Vorbis files | |
| 184 | Filters, echo and reverberation | |
| 185 | Synthesised instruments and effects | |
| 186 | Sound on Linux | |
| **Vulkan on the desktop** | | |
| 187 | A WGSL parser and type checker | |
| 188 | SPIR-V from WGSL | |
| 189 | Vulkan devices, memory and commands | |
| 190 | The scene drawn with Vulkan to an image | |
| 191 | Textures, environments, shadows and finish with Vulkan | |
| 192 | Vulkan in windows | |
| 193 | Wayland windows | |
| 194 | Gamepads, dead keys and full screen on Linux | |
| **Tools and release** | | |
| 195 | A viewer window for models and scenes | |
| 196 | Animated PNG turntables from the command | |
| 197 | Files that reload when they change | |
| 198 | A profiler with a view on screen | |
| 199 | Example gallery in the browser | |
| 200 | New benchmark run, documentation, version 0.2.0 | |
