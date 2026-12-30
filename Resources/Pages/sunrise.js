'use strict';
// The welcome's sunrise (kite://welcome): the valley before dawn, then its painted sun climbing out
// from between the mountains, and the light with it. One fragment shader over valley.heic, drawn only
// while the sun moves. It ends on the painting itself, so the canvas goes away and the river flows.
const sunrise = (() => {
  // The mountains' outline in the painting, left to right, in thousandths of its height.
  const outline = [
    390,390,390,388,387,385,382,380,377,375,369,364,359,353,347,339,333,324,319,315,310,309,311,314,316,
    319,324,333,341,348,355,364,370,376,381,386,388,390,391,390,386,384,380,376,374,369,366,364,360,357,
    353,349,346,342,342,346,350,357,362,366,373,391,408,428,435,444,462,476,476,476,474,473,472,473,478,
    484,489,492,494,505,512,517,520,521,523,527,531,533,531,523,521,516,510,503,495,488,485,485,488,489,
    492,489,484,475,466,458,448,439,431,423,420,417,414,410,406,402,401,391,396,400,404,409,414,418,423,
    425,425,423,420,418,412,407,402,398,392,388,384,375,369,362,359,355,353,350,354,359,364,369,371,375,
    380,387,392,397,403,409,415,422,429,429,424,419,415,411,406,402,398,392,388,385,380,376,376,377,377];
  const vertex = 'attribute vec2 a; varying vec2 v; void main() { v = vec2(a.x, 1. - a.y); gl_Position = vec4(a * 2. - 1., 0., 1.); }';
  const fragment = `
precision highp float;
varying vec2 v;
uniform sampler2D art, ridge;
uniform float p;                       // 0 before dawn … 1 the painting itself, untouched
const float wide = 1.7158;             // the painting's width / height
const vec2 disc = vec2(.6313, .1415);  // the painted sun
const vec2 gap = vec2(.4975, .600);    // behind the lowest point of the far mountains
float luma(vec3 c) { return dot(c, vec3(.3, .59, .11)); }
float far(vec2 a, vec2 b) { return distance(a * vec2(wide, 1.), b * vec2(wide, 1.)); }

void main() {
  vec3 c = texture2D(art, v).rgb;
  float line = .3 + .25 * texture2D(ridge, vec2(v.x, .5)).r;
  // Near the outline the paint itself decides: the sky is far bluer than any rock.
  float edge = clamp(.5 + (v.y - line) * 55. + (c.r / max(c.b, .01) - .47) * 5., 0., 1.);
  float land = smoothstep(.45, .8, edge);

  // The sun climbs out of the valley and curves over to its place in the painting.
  float up = smoothstep(.08, 1., p);
  vec2 bend = vec2(.500, .235);
  vec2 sun = mix(mix(gap, bend, up), mix(bend, disc, up), up);
  float away = far(v, sun);
  float dawn = smoothstep(.0, .34, p) * (1. - smoothstep(.48, 1., p));   // the colors of the sky come and go
  float day = smoothstep(.10, .95, p);

  // The painted sky without its sun, dark at first.
  vec3 plain = texture2D(art, v + vec2(-.17, .02)).rgb;
  vec3 brush = mix(plain, c, smoothstep(.12, .19, far(v, disc)));
  vec3 sky = brush * mix(vec3(.26, .30, .46), vec3(1.), day);
  float grain = 1. + (luma(brush) - .2) * 1.6;
  float low = smoothstep(.02, .56, v.y);
  float near = exp(-pow(abs(v.x - mix(.4975, sun.x, .5)) * 1.9, 2.));
  vec3 violet = vec3(.36, .25, .52), rose = vec3(.86, .42, .46), amber = vec3(1., .67, .38);
  vec3 band = mix(violet, rose, smoothstep(.35, .78, low));
  band = mix(band, amber, smoothstep(.72, 1., low) * near);
  sky = mix(sky, band * grain, dawn * smoothstep(.05, 1., low) * (.42 + .5 * near));

  // Its light in the air, then the painted sun itself, redder while it is low.
  float height = smoothstep(.55, .1415, sun.y);
  vec3 fire = mix(vec3(1., .42, .22), vec3(1., .80, .52), height);
  float shown = smoothstep(.08, .24, p);
  sky += fire * shown * (1. - day * .9) * (exp(-away * 5.) * .38 + exp(-away * 15.) * .20);
  vec2 at = disc + v - sun;
  vec3 halo = max(texture2D(art, at).rgb - texture2D(art, at + vec2(-.17, .02)).rgb, 0.);
  float body = 1. - smoothstep(.0405, .0435, away);
  sky = mix(sky + halo * (1. - smoothstep(.13, .19, away)) * shown * day, mix(vec3(1., .91, .68) * (.55 + .55 * luma(texture2D(art, at).rgb)), texture2D(art, at).rgb, height), body * shown);

  // The land wakes from the peaks down: warm paint waits in the shade until the light reaches it.
  float warm = smoothstep(.9, 1.35, c.r / max(c.b, .01));
  float reach = smoothstep(0., .42, p * 1.36 - (v.y - .33) * 1.1 - .12);
  vec3 shade = mix(c, luma(c) * vec3(.62, .66, .88), warm * .85);
  vec3 ground = mix(shade * vec3(.30, .34, .50), c, reach);
  ground *= mix(vec3(.62, .66, .80), vec3(1.), day * .6 + reach * .4);
  ground += c * vec3(1., .52, .26) * dawn * reach * (.10 + .55 * warm);
  // Glow on the slopes round the gap, and haze in it.
  float spill = exp(-far(v, vec2(.4975, .54)) * 4.2) * dawn;
  ground = mix(ground, mix(rose, amber, .55), spill * .34 * smoothstep(.72, .5, v.y));

  gl_FragColor = vec4(mix(mix(sky, ground, land), c, smoothstep(.86, 1., p)), 1.);
}`;

  const canvas = document.querySelector('.valley .sky');
  const image = document.querySelector('.valley img');
  const hold = 200, length = 3800;
  let gl = null, place = null, stopped = false;

  function compile() {
    gl = canvas.getContext('webgl', { alpha: false, antialias: false, depth: false, powerPreference: 'low-power' });
    if (!gl) return false;
    const program = gl.createProgram();
    for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      gl.attachShader(program, shader);
    }
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return false;
    gl.useProgram(program);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, 0, 1, 0, 0, 1, 1, 1]), gl.STATIC_DRAW);
    const corner = gl.getAttribLocation(program, 'a');
    gl.enableVertexAttribArray(corner);
    gl.vertexAttribPointer(corner, 2, gl.FLOAT, false, 0, 0);
    const texture = (unit) => {
      gl.activeTexture(gl.TEXTURE0 + unit);
      gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
      for (const [key, value] of [[gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE],
        [gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR]]) gl.texParameteri(gl.TEXTURE_2D, key, value);
    };
    // The painting at the size it is drawn, not its full 5120 pixels.
    const small = document.createElement('canvas');
    small.width = canvas.width;
    small.height = canvas.height;
    small.getContext('2d').drawImage(image, 0, 0, small.width, small.height);
    texture(0);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGB, gl.RGB, gl.UNSIGNED_BYTE, small);
    texture(1);
    const steps = 1024, heights = new Uint8Array(steps * 4);
    for (let i = 0; i < steps; i++) {
      const at = i / (steps - 1) * (outline.length - 1), k = Math.min(outline.length - 2, Math.floor(at));
      const height = (outline[k] + (outline[k + 1] - outline[k]) * (at - k)) / 1000;
      heights[i * 4] = Math.round((height - .3) / .25 * 255);   // .30 to .55 of the height, for finer steps
    }
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, steps, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, heights);
    gl.uniform1i(gl.getUniformLocation(program, 'art'), 0);
    gl.uniform1i(gl.getUniformLocation(program, 'ridge'), 1);
    place = gl.getUniformLocation(program, 'p');
    gl.viewport(0, 0, canvas.width, canvas.height);
    return !gl.getError();
  }

  function draw(p) {
    gl.uniform1f(place, p);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
  }

  /** Ready to draw? Without WebGL the painting itself stays. */
  async function prepare() {
    await image.decode();
    const scale = Math.min(2, devicePixelRatio || 1);
    canvas.width = Math.min(2560, Math.round(canvas.clientWidth * scale));
    canvas.height = Math.round(canvas.width * 2984 / 5120);
    if (!compile()) { canvas.remove(); return false; }
    canvas.addEventListener('webglcontextlost', () => canvas.remove());
    return true;
  }

  /** Leaves the painting itself. */
  function finish() {
    stopped = true;
    canvas.remove();
    gl?.getExtension('WEBGL_lose_context')?.loseContext();
    gl = null;
  }

  /** Plays it and resolves once the painting is there, untouched. */
  function play() {
    draw(0);
    canvas.animate([{ opacity: 0 }, { opacity: 1 }], 350);
    return new Promise((done) => {
      let began = 0;
      const frame = (now) => {
        if (stopped) return done();
        if (!began) began = now;
        const t = Math.min(1, Math.max(0, (now - began - hold) / length));
        draw((1 - Math.cos(Math.PI * t)) / 2);
        t < 1 ? requestAnimationFrame(frame) : done();
      };
      requestAnimationFrame(frame);
      // An occluded window gets no frames: don't wait for them.
      setTimeout(() => { if (!began) done(); }, 1000);
    });
  }
  return { prepare, play, finish };
})();
