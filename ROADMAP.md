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
