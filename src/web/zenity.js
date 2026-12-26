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
    beginComputePass: () => {
      encoder ??= device.createCommandEncoder();
      pass = encoder.beginComputePass();
    },
    dispatch: (groups) => pass.dispatchWorkgroups(groups),
    beginPass: (ptr, len) => {
      encoder ??= device.createCommandEncoder();
      pass = encoder.beginRenderPass(parse(ptr, len));
    },
    setPipeline: (id) => pass.setPipeline(objects[id]),
    setBindGroup: (index, id) => pass.setBindGroup(index, objects[id]),
    setVertexBuffer: (slot, id, offset) => pass.setVertexBuffer(slot, objects[id], offset),
    setIndexBuffer: (id) => pass.setIndexBuffer(objects[id], "uint32"),
    draw: (vertices, instances, firstInstance) => pass.draw(vertices, instances, 0, firstInstance),
    drawIndexed: (indices, instances, firstInstance) => pass.drawIndexed(indices, instances, 0, 0, firstInstance),
    drawIndexedIndirect: (id, offset) => pass.drawIndexedIndirect(objects[id], offset),
    endPass: () => pass.end(),
    capturePointer: (wanted) => {
      app.wantsPointer = Boolean(wanted);
      if (!wanted && document.pointerLockElement === canvas) document.exitPointerLock();
    },
    submit: () => {
      device.queue.submit([encoder.finish()]);
      encoder = undefined;
    },
  };

  const { instance } = await WebAssembly.instantiateStreaming(fetch(wasmUrl), { zenity });
  wasm = app.exports = instance.exports;
  /** Draws one frame at the canvas's current size. */
  app.frame = (seconds) => {
    readGamepads(wasm);
    wasm.zenity_frame(seconds, canvas.width, canvas.height, canvas.width / canvas.clientWidth || 1);
    if (app.error) throw app.error;
    playSound(app, seconds);
  };
  wasm.zenity_init();
  if (app.error) throw app.error;
  listen(app);
  return app;
}

/** Keeps the speakers supplied for longer than a frame takes. */
function playSound(app, seconds) {
  const { exports: wasm } = app;
  if (!wasm.zenity_audio_used()) return;
  // Browsers allow sound only after the user has done something on the page.
  if (!app.audio && app.touched) app.audio = new AudioContext();
  const passed = Math.min(0.1, Math.max(0, seconds - (app.soundSeconds ?? seconds)));
  app.soundSeconds = seconds;
  if (app.audio?.state === "running") {
    schedule(app, app.audio, app.audio.currentTime + 0.1);
  } else {
    // Sounds go by unheard, or all would start at once later.
    for (let left = Math.round(passed * 48000); left > 0; left -= 512) wasm.zenity_mix(left, 48000);
  }
}

/** Hands sound to `context` until it lasts to the time `until`. */
export function schedule(app, context, until) {
  const rate = context.sampleRate;
  // Counted in samples, so that pieces follow each other exactly. After a pause it starts afresh.
  if (!(app.soundEnd / rate >= context.currentTime)) app.soundEnd = Math.ceil((context.currentTime + 0.01) * rate);
  while (app.soundEnd / rate < until) {
    const buffer = context.createBuffer(2, 512, rate);
    const at = app.exports.zenity_mix(512, rate);
    const samples = new Float32Array(app.exports.memory.buffer, at, 1024);
    for (let side = 0; side < 2; side++) {
      const out = buffer.getChannelData(side);
      for (let i = 0; i < 512; i++) out[i] = samples[2 * i + side];
    }
    const source = new AudioBufferSourceNode(context, { buffer });
    source.connect(context.destination);
    source.start(app.soundEnd / rate);
    app.soundEnd += 512;
  }
}

/** Browsers have no events for sticks and buttons, so this asks for them each frame. */
function readGamepads(wasm) {
  // Not available on pages without a secure connection.
  const pads = navigator.getGamepads?.() ?? [];
  for (let i = 0; i < Math.min(pads.length, 4); i++) {
    const pad = pads[i];
    if (pad?.connected && pad.mapping === "standard") {
      const buttons = pad.buttons.reduce((bits, b, at) => (b.pressed && at < 32 ? bits | (1 << at) : bits), 0);
      wasm.zenity_gamepad(i, true, buttons, ...pad.axes.slice(0, 4), pad.buttons[6].value, pad.buttons[7].value);
    } else {
      wasm.zenity_gamepad(i, false, 0, 0, 0, 0, 0, 0, 0);
    }
  }
}

/** Passes keyboard, mouse and touch events on the canvas to WebAssembly. */
function listen(app) {
  const { canvas, exports: wasm } = app;
  // Only elements with a tabindex get key events.
  if (!canvas.hasAttribute("tabindex")) canvas.tabIndex = 0;
  const key = (e, down) => {
    const { written } = new TextEncoder().encodeInto(e.code, new Uint8Array(wasm.memory.buffer, wasm.zenity_name_buffer(), 32));
    wasm.zenity_key(written, down);
    // Leaves shortcuts to the browser, and Tab so that people can leave the canvas.
    if (!e.ctrlKey && !e.metaKey && !e.altKey && e.code !== "Tab" && !/^F\d/.test(e.code)) e.preventDefault();
  };
  canvas.addEventListener("keydown", (e) => {
    key(e, true);
    // Other keys have names, such as "Enter".
    if (!e.ctrlKey && !e.metaKey && [...e.key].length === 1) wasm.zenity_text(e.key.codePointAt(0));
  });
  canvas.addEventListener("keyup", (e) => key(e, false));
  for (const type of ["keydown", "pointerdown", "pointerup"]) canvas.addEventListener(type, (e) => {
    if (!e.isTrusted) return;
    app.touched = true;
    // Some browsers start sound only from here, and stop it when the page is in the background.
    if (!app.audio && wasm.zenity_audio_used()) app.audio = new AudioContext();
    if (app.audio && app.audio.state !== "running") app.audio.resume().catch(() => {});
  });
  canvas.addEventListener("blur", () => wasm.zenity_focus_lost());

  const scale = () => [canvas.width / canvas.clientWidth, canvas.height / canvas.clientHeight];
  const move = (e) => {
    const [x, y] = scale();
    wasm.zenity_pointer(e.offsetX * x, e.offsetY * y, e.movementX * x, e.movementY * y);
  };
  canvas.addEventListener("pointermove", move);
  // Pointer events count several buttons as one press, so these are mouse events.
  canvas.addEventListener("mousedown", (e) => wasm.zenity_button(e.button, true));
  window.addEventListener("mouseup", (e) => wasm.zenity_button(e.button, false));
  canvas.addEventListener("pointerdown", (e) => {
    move(e);
    if (e.pointerType === "touch") {
      // Browsers would send a mouse click as well, and focus the canvas only then.
      e.preventDefault();
      canvas.focus();
    }
    if (document.pointerLockElement === canvas) return;
    // Browsers allow this only while handling a click, and the user can refuse.
    if (app.wantsPointer) return Promise.resolve(canvas.requestPointerLock()).catch(() => {});
    // Keeps following a drag that leaves the canvas. Fails for events that a script made.
    if (e.isTrusted) canvas.setPointerCapture(e.pointerId);
  });
  // Or the browser would scroll and zoom the page, and stop sending events.
  canvas.style.touchAction = "none";
  ["pointerdown", "pointermove", "pointerup", "pointercancel"].forEach((type, i) => canvas.addEventListener(type, (e) => {
    const [x, y] = scale();
    if (e.pointerType === "touch") wasm.zenity_touch(e.pointerId, i, e.offsetX * x, e.offsetY * y);
  }));
  document.addEventListener("pointerlockchange", () => wasm.zenity_pointer_captured(document.pointerLockElement === canvas));
  canvas.addEventListener("contextmenu", (e) => e.preventDefault());
  canvas.addEventListener("wheel", (e) => {
    // Some browsers count lines or pages instead of pixels.
    const unit = [1, 16, canvas.clientHeight][e.deltaMode];
    wasm.zenity_wheel(e.deltaX * unit, e.deltaY * unit);
    e.preventDefault();
  }, { passive: false });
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
