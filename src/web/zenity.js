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

  const bindGroupLayout = device.createBindGroupLayout({
    entries: [{ binding: 0, visibility: GPUShaderStage.VERTEX | GPUShaderStage.FRAGMENT, buffer: {} }],
  });
  const layout = device.createPipelineLayout({ bindGroupLayouts: [bindGroupLayout] });

  // WebAssembly refers to GPU objects by index. Index 0 is never used.
  const objects = [null];
  const free = [];
  const add = (object) => {
    const id = free.pop() ?? objects.length;
    objects[id] = object;
    return id;
  };

  let wasm, encoder, pass, depth;
  const bytes = (ptr, len) => new Uint8Array(wasm.memory.buffer, ptr, len);
  const text = (ptr, len) => new TextDecoder().decode(bytes(ptr, len));

  const zenity = {
    fail: (ptr, len) => fail(text(ptr, len)),
    createBuffer: (size, usage) => add(device.createBuffer({ size, usage })),
    writeBuffer: (id, ptr, len) => device.queue.writeBuffer(objects[id], 0, wasm.memory.buffer, ptr, len),
    destroyBuffer: (id) => {
      objects[id].destroy();
      objects[id] = null;
      free.push(id);
    },
    createBindGroup: (buffer) => add(device.createBindGroup({
      layout: bindGroupLayout,
      entries: [{ binding: 0, resource: { buffer: objects[buffer] } }],
    })),
    createPipeline: (codePtr, codeLen, jsonPtr, jsonLen) => {
      const module = device.createShaderModule({ code: text(codePtr, codeLen) });
      const state = JSON.parse(text(jsonPtr, jsonLen));
      Object.assign(state.vertex, { module });
      return add(device.createRenderPipeline({
        ...state, layout, fragment: { module, targets: [{ format: viewFormat }] },
      }));
    },
    beginPass: (bindGroup, r, g, b) => {
      const target = context.getCurrentTexture();
      if (depth?.width !== target.width || depth?.height !== target.height) {
        depth?.destroy();
        depth = device.createTexture({
          size: [target.width, target.height],
          format: "depth32float",
          usage: GPUTextureUsage.RENDER_ATTACHMENT,
        });
      }
      encoder = device.createCommandEncoder();
      pass = encoder.beginRenderPass({
        colorAttachments: [{
          view: target.createView({ format: viewFormat }),
          clearValue: [r, g, b, 1], loadOp: "clear", storeOp: "store",
        }],
        depthStencilAttachment: {
          view: depth.createView(), depthClearValue: 1, depthLoadOp: "clear", depthStoreOp: "discard",
        },
      });
      pass.setBindGroup(0, objects[bindGroup]);
    },
    setPipeline: (id) => pass.setPipeline(objects[id]),
    setVertexBuffer: (slot, id) => pass.setVertexBuffer(slot, objects[id]),
    setIndexBuffer: (id) => pass.setIndexBuffer(objects[id], "uint32"),
    drawIndexed: (indices, instances, firstInstance) => pass.drawIndexed(indices, instances, 0, 0, firstInstance),
    endPass: () => {
      pass.end();
      device.queue.submit([encoder.finish()]);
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
