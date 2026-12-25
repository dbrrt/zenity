// Browser boundary for zenity. Forwards WebGPU calls from WebAssembly and events to it.
// Engine logic belongs in Zig.

/**
 * Loads a zenity program that draws to `canvas`. Rejects if WebGPU is unavailable.
 * `powerPreference` picks a GPU where there are several, as in WebGPU's requestAdapter.
 */
export async function load(canvas, wasmUrl, { powerPreference = "high-performance" } = {}) {
  const adapter = await navigator.gpu?.requestAdapter({ powerPreference });
  if (!adapter) throw new Error("This browser or device does not support WebGPU.");
  const device = await adapter.requestDevice({
    requiredLimits: { maxBufferSize: adapter.limits.maxBufferSize },
  });

  const app = { canvas, device, adapter, error: null, onerror: (e) => console.error(e) };
  const fail = (message) => {
    app.error ??= new Error(message);
    app.onerror(app.error);
  };
  device.addEventListener("uncapturederror", (e) => fail(e.error.message));
  device.lost.then((info) => info.reason !== "destroyed" && fail(`GPU device lost: ${info.message}`));

  const format = navigator.gpu.getPreferredCanvasFormat();
  const viewFormat = `${format}-srgb`;
  const context = canvas.getContext("webgpu");
  context.configure({ device, format, viewFormats: [viewFormat], alphaMode: "opaque" });

  // WebAssembly refers to GPU objects by index. Index 0 is never used.
  const objects = [null];
  const free = [];
  const add = (object) => {
    const id = free.pop() ?? objects.length;
    objects[id] = object;
    return id;
  };

  let wasm, encoder, pass;
  const text = (ptr, len) => new TextDecoder().decode(new Uint8Array(wasm.memory.buffer, ptr, len));
  // Descriptions are JSON in which {"$": 5} stands for object 5.
  const parse = (ptr, len) => JSON.parse(text(ptr, len), (_, v) => (v?.$ === undefined ? v : objects[v.$]));

  const zenity = {
    fail: (ptr, len) => fail(text(ptr, len)),
    canvasIsBgra: () => format === "bgra8unorm",
    canvasView: () => add(context.getCurrentTexture().createView({ format: viewFormat })),
    create: (methodPtr, methodLen, ptr, len) => add(device[text(methodPtr, methodLen)](parse(ptr, len))),
    createView: (texture, ptr, len) => add(objects[texture].createView(parse(ptr, len))),
    release: (id) => {
      objects[id].destroy?.();
      objects[id] = null;
      free.push(id);
    },
    writeBuffer: (id, offset, ptr, len) => device.queue.writeBuffer(objects[id], offset, wasm.memory.buffer, ptr, len),
    writeTexture: (ptr, len, dataPtr, dataLen) => {
      const { to, layout, size } = parse(ptr, len);
      device.queue.writeTexture(to, new Uint8Array(wasm.memory.buffer, dataPtr, dataLen), layout, size);
    },
    beginPass: (ptr, len) => {
      encoder ??= device.createCommandEncoder();
      pass = encoder.beginRenderPass(parse(ptr, len));
    },
    setPipeline: (id) => pass.setPipeline(objects[id]),
    setBindGroup: (index, id) => pass.setBindGroup(index, objects[id]),
    setVertexBuffer: (slot, id) => pass.setVertexBuffer(slot, objects[id]),
    setIndexBuffer: (id) => pass.setIndexBuffer(objects[id], "uint32"),
    draw: (vertices, instances, firstInstance) => pass.draw(vertices, instances, 0, firstInstance),
    drawIndexed: (indices, instances, firstInstance) => pass.drawIndexed(indices, instances, 0, 0, firstInstance),
    endPass: () => pass.end(),
    submit: () => {
      device.queue.submit([encoder.finish()]);
      encoder = undefined;
    },
  };

  const { instance } = await WebAssembly.instantiateStreaming(fetch(wasmUrl), { zenity });
  wasm = app.exports = instance.exports;
  /** Draws one frame at the canvas's current size. */
  app.frame = (seconds) => {
    wasm.zenity_frame(seconds, canvas.width, canvas.height);
    if (app.error) throw app.error;
  };
  wasm.zenity_init();
  if (app.error) throw app.error;
  return app;
}

/** Draws continuously, keeping the canvas resolution equal to its size on screen. */
export function run(app) {
  const { canvas } = app;
  const step = (ms) => {
    const width = Math.max(1, Math.round(canvas.clientWidth * devicePixelRatio));
    const height = Math.max(1, Math.round(canvas.clientHeight * devicePixelRatio));
    if (canvas.width !== width) canvas.width = width;
    if (canvas.height !== height) canvas.height = height;
    app.frame(ms / 1000);
    requestAnimationFrame(step);
  };
  requestAnimationFrame(step);
}
