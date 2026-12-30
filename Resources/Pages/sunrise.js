'use strict';
// The welcome's sunrise (kite://welcome): the valley painting at night, then the sun coming up
// between its mountains and the light with it. One fragment shader over valley.heic, drawn only
// while the sun moves; the last frame stays as the picture behind the whole setup.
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
uniform float p;                       // 0 night … .84 the sun is up (1 would be full day)
const float wide = 1.7158;             // the painting's width / height
const vec2 moon = vec2(.6313, .1415);

vec3 four(vec3 a, vec3 b, vec3 c, vec3 d, float t) {   // night, first light, sunrise, morning
  return t < .34 ? mix(a, b, smoothstep(0., .34, t)) : t < .68 ? mix(b, c, smoothstep(.34, .68, t)) : mix(c, d, smoothstep(.68, 1., t));
}
float luma(vec3 c) { return dot(c, vec3(.3, .59, .11)); }

void main() {
  vec3 c = texture2D(art, v).rgb;
  float line = .3 + .25 * texture2D(ridge, vec2(v.x, .5)).r;
  // Near the outline the paint itself decides: the sky is far bluer than any rock.
  float edge = clamp(.5 + (v.y - line) * 55. + (c.r / max(c.b, .01) - .47) * 5., 0., 1.);
  float land = smoothstep(.45, .8, edge);

  // The sky: a new color, with the painting's brushwork and clouds kept.
  float away = distance(v * vec2(wide, 1.), moon * vec2(wide, 1.));
  float hidden = smoothstep(.12, .19, away);
  vec3 plain = texture2D(art, v + vec2(-.17, .02)).rgb;       // the patch of sky beside the moon
  vec3 brush = mix(plain, c, hidden);
  float stroke = luma(brush) - .215;
  float cloud = smoothstep(.05, .2, stroke);
  float h = v.y / .53;
  vec3 top = four(vec3(.035, .06, .15), vec3(.07, .11, .27), vec3(.12, .24, .52), vec3(.15, .35, .68), p);
  vec3 mid = four(vec3(.06, .10, .23), vec3(.20, .18, .40), vec3(.30, .36, .66), vec3(.27, .49, .79), p);
  vec3 low = four(vec3(.09, .14, .30), vec3(.62, .33, .44), vec3(.93, .60, .52), vec3(.72, .80, .90), p);
  vec3 rim = four(vec3(.11, .17, .35), vec3(.93, .49, .36), vec3(1., .78, .50), vec3(1., .90, .70), p);
  vec3 sky = mix(top, mid, smoothstep(0., .62, h));
  sky = mix(sky, low, smoothstep(.56, .9, h));
  sky = mix(sky, rim, smoothstep(.82, 1.02, h));
  sky *= 1. + stroke * 2.4;
  sky = mix(sky, mix(vec3(.30, .30, .46), mix(vec3(1., .66, .56), vec3(1., .95, .90), smoothstep(.5, 1., p)), smoothstep(.1, .5, p)), cloud * .55);
  // The moon goes down in the morning light.
  sky += max(c - plain, 0.) * (1. - smoothstep(.13, .19, away)) * (1. - smoothstep(.12, .5, p));

  // The sun, from behind the far mountains to just above them.
  float up = smoothstep(.16, 1., p);
  vec2 sun = vec2(.4975, mix(.60, .447, up));
  vec2 d = (v - sun) * vec2(wide, 1.);
  float r = length(d), angle = atan(d.y, d.x);
  float shown = smoothstep(.14, .5, p);
  float rays = .5 + .3 * sin(angle * 23. + stroke * 40.) * sin(angle * 9. + 1.3) + .2 * sin(angle * 41. + r * 9.);
  vec3 warm = mix(vec3(1., .42, .22), vec3(1., .86, .58), smoothstep(.3, .95, p));
  float shine = shown * exp(-r * mix(4.6, 8.5, p)) * (.76 + .16 * rays);
  sky = mix(mix(sky, warm, shine), sky + warm * shine * (1. - sky), smoothstep(.4, .9, p));
  float disc = 1. - smoothstep(.0445, .0465, r);
  vec3 face = mix(vec3(1., .40, .15), vec3(1., .85, .46), smoothstep(.35, .95, p)) * (1. + stroke * 1.5);
  sky = mix(sky, face, disc);

  // The land: dark and blue, then lit from the valley. The peaks catch the light first.
  float day = smoothstep(.2, 1., p);
  float gold = smoothstep(.02, .30, c.r - c.b);               // painted light: rock faces, the river
  float light = smoothstep(.0, .22, p - .18 - (v.y - .36) * .75);
  vec3 cold = mix(vec3(luma(c)), c, .75) * vec3(.34, .40, .60);
  cold = mix(cold, vec3(luma(c)) * vec3(.26, .30, .48), gold);
  vec3 lit = c * mix(vec3(1.02, .88, .90), vec3(1.22, 1.20, 1.10), day);
  vec3 ground = mix(cold, lit, light * mix(.75, 1., day));
  ground += c * warm * shown * exp(-r * 3.4) * .55;
  // Morning haze between the ranges.
  float haze = smoothstep(.70, .42, v.y) * shown * .30;
  ground = mix(ground, mix(low, rim, .5), haze * (1. - gold * .6));

  gl_FragColor = vec4(mix(sky, ground, land), 1.);
}`;

  const canvas = document.querySelector('.valley .sky');
  const image = document.querySelector('.valley img');
  const hold = 250, length = 3400, morning = .84;
  let gl = null, place = null, began = 0, finished = false;

  function compile() {
    // Kept after it is drawn: nothing redraws it when the page is shown again.
    gl = canvas.getContext('webgl', { alpha: false, antialias: false, depth: false, preserveDrawingBuffer: true, powerPreference: 'low-power' });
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

  /** The morning at once: reduced motion, or a page that was opened again. */
  function finish() {
    if (finished) return;
    finished = true;
    if (gl && place) draw(morning);
  }

  /** Plays it; `reveal` runs once the sun is up far enough for the words. */
  function play(reveal) {
    draw(0);
    canvas.animate([{ opacity: 0 }, { opacity: 1 }], 350);
    let revealed = false;
    const frame = (now) => {
      if (finished) return;
      if (!began) began = now;
      const t = Math.min(1, Math.max(0, (now - began - hold) / length));
      draw(morning * (1 - Math.cos(Math.PI * t)) / 2);
      if (t > .62 && !revealed) { revealed = true; reveal(); }
      if (t < 1) requestAnimationFrame(frame);
      else finished = true;
    };
    requestAnimationFrame(frame);
  }
  return { prepare, play, finish };
})();
