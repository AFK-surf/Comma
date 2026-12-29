/**
 * GPU look of a whiteboard card while its task runs (frosted normal-map clouds
 * and a rising Comma brand-blue OKLCH light wave) and while its finished image comes in
 * (a bottom-to-top refraction wave that un-blurs into the sharp image). The chat
 * also draws its video placeholder here (`media-placeholder.glsl`).
 *
 * One shared offscreen WebGL canvas per renderer, created only when a card
 * needs it. Its size is fixed at creation; each card renders into the
 * bottom-left `drawW × drawH` viewport, and the renderer copies that region
 * onto its Canvas2D with `drawImage`. Loading cards render at most 192 px on
 * their long edge (the field is low-frequency, bilinear upsampling is enough);
 * reveals render at most 768 px. All time comes from the renderer's `nowMs`
 * (the UI clock). Without WebGL (jsdom, a lost context) a Canvas2D gradient
 * draws the same two phases.
 *
 * Shader math and uniform slots: the skeleton-shader spec shared with Pion
 * (`whiteboard_skeleton.pion`), §3.
 */

import { MEDIA_PLACEHOLDER_GLSL } from "./mediaPlaceholderShader.generated";
import { WHITEBOARD_NORMAL_MAP_PNG_DATA_URL } from "./whiteboardNormalMap.generated";

/** Long edge, in device px, of a loading card's render. */
export const SKELETON_LOADING_MAX_PX = 192;
/** Long edge, in device px, of a revealing card's render. */
export const SKELETON_REVEAL_MAX_PX = 768;
/** Width, in device px, of a video placeholder's render: twice its widest box. */
export const SKELETON_MEDIA_MAX_PX = 768;
/** A video placeholder's ribs are sharp across and soft along: it renders an eighth of its height. */
const VIDEO_VERTICAL_SCALE = 0.125;
/** The shader's clock starts over after this many seconds: a whole number of every light's and cloud's periods. */
const SKELETON_CLOCK_WRAP_S = 14_000;
/**
 * Side of the shared offscreen GL canvas: an atlas every card of a frame renders
 * into before any is copied. Sized once, never resized.
 */
export const SKELETON_ATLAS_PX = 1536;
/** Below this many CSS px on either side a card is a flat tone, never shaded. */
export const SKELETON_MIN_SHADED_PX = 4;

/** Period of the loading wave, in seconds. */
const WAVE_PERIOD_S = 2.8;
/** Period of a video placeholder's light, in seconds (`ML_PERIOD`). */
const MEDIA_PERIOD_S = 1.6;

/**
 * What the shader draws: an image being made, an image coming in, a video from
 * being made to uncovered. The last leaves what it uncovers transparent, so its
 * canvas is cleared before each copy.
 */
export const SKELETON_MODE = { image: 0, reveal: 1, video: 2 } as const;
export type SkeletonMode = (typeof SKELETON_MODE)[keyof typeof SKELETON_MODE];

export type SkeletonImageSource = HTMLImageElement | HTMLCanvasElement | ImageBitmap;

export interface SkeletonCrop {
  u0: number;
  v0: number;
  u1: number;
  v1: number;
}

/** One card's draw. The renderer keeps one of these and refills it per card. */
export interface SkeletonDrawParams {
  nodeId: string;
  nowMs: number;
  /** Card rectangle in the 2D context's CSS-px space. */
  x: number;
  y: number;
  w: number;
  h: number;
  dpr: number;
  mode: SkeletonMode;
  /** Linear progress in [0, 1] of the reveal, or of a video's landing (0 while it is made). */
  revealP: number;
  reducedMotion: boolean;
  image: SkeletonImageSource | null;
  imageWidth: number;
  imageHeight: number;
  crop: SkeletonCrop;
}

export interface SkeletonShaderStats {
  /** Cards drawn through the WebGL program. */
  gpuDraws: number;
  /** Cards drawn by the Canvas2D fallback. */
  fallbackDraws: number;
  /** Times the GL canvas' backing store was sized (1 per context, never per frame). */
  canvasResizes: number;
  /** Reveal image textures uploaded. */
  imageUploads: number;
  /** Reveal image textures alive now. */
  liveImageTextures: number;
}

export interface WhiteboardSkeletonShaderOptions {
  /** Called when the normal map has decoded and cards can switch to the GPU look. */
  onReady?: () => void;
  /** Makes the offscreen canvas; tests pass `() => null` to force the fallback. */
  createCanvas?: () => HTMLCanvasElement | null;
  /** A canvas the page shows: `paint` draws one card over all of it. No atlas, no copy. */
  canvas?: HTMLCanvasElement;
  /** Draws the Canvas2D stand-in only: WebGL did not work on this page. */
  flat?: boolean;
}

/** Deterministic per-card phase in [0, 1) from the node id (FNV-1a). */
export function skeletonSeed(nodeId: string): number {
  let h = 0x811c9dc5;
  for (let i = 0; i < nodeId.length; i++) {
    h ^= nodeId.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return (h >>> 0) / 4294967296;
}

/** Device-px size of a card's render: aspect kept, long edge capped by phase. */
export function skeletonRenderSize(
  w: number,
  h: number,
  dpr: number,
  mode: SkeletonMode
): { drawW: number; drawH: number } {
  if (mode === SKELETON_MODE.video) {
    const drawW = Math.max(1, Math.min(SKELETON_MEDIA_MAX_PX, Math.round(w * dpr)));
    const drawH = Math.round((drawW / Math.max(w, 1)) * h * VIDEO_VERTICAL_SCALE);
    return { drawW, drawH: Math.max(1, Math.min(SKELETON_MEDIA_MAX_PX, drawH)) };
  }
  const cap = mode === 0 ? SKELETON_LOADING_MAX_PX : SKELETON_REVEAL_MAX_PX;
  const pw = Math.max(1, w * dpr);
  const ph = Math.max(1, h * dpr);
  const scale = Math.min(1, cap / Math.max(pw, ph));
  return {
    drawW: Math.max(1, Math.min(cap, Math.round(pw * scale))),
    drawH: Math.max(1, Math.min(cap, Math.round(ph * scale))),
  };
}

/** Eased reveal progress, as the shader eases it. */
export function revealEase(p: number): number {
  return 1 - Math.pow(1 - Math.min(1, Math.max(0, p)), 2.35);
}

// Each atlas slot has a 1px guard ring, so the bilinear copy out of the shared
// canvas never reads a neighbour's texels; u_s maps the card's own pixel centres
// back onto uv 0..1 (xy scale, zw offset).
const VERTEX = `attribute vec2 a_p;uniform vec4 u_s;varying vec2 v_uv;
void main(){v_uv=vec2((a_p.x*.5+.5)*u_s.x-u_s.z,1.-((a_p.y*.5+.5)*u_s.y-u_s.w));gl_Position=vec4(a_p,0.,1.);}`;

// v_uv: (0,0) top-left .. (1,1) bottom-right of the card.
// u_p[0] = time_sec, mode, reveal_p, aspect
// u_p[1] = bg_r, bg_g, bg_b, is_dark
// u_p[2] = seed, reduced_motion, crop_u0, crop_v0
// u_p[3] = crop_u1, crop_v1, checker_x, checker_y
// Video: reveal_p is the landing, u_p[2].zw the card in CSS px.
const FRAGMENT = `
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
uniform sampler2D u_nmap;
uniform sampler2D u_img;
uniform vec4 u_p[4];
varying vec2 v_uv;

vec3 wb_sample_nh(vec2 p){
  vec2 h=fract(p*.5);
  vec2 q=abs(h*2.-1.);
  vec2 sgn=2.*step(vec2(.5),h)-1.;
  vec4 raw=texture2D(u_nmap,q);
  return vec3((raw.rg*2.-1.)*sgn,raw.b);
}
vec3 wb_oklch_to_srgb(float L,float C,float H){
  float rad=H*.01745329252;
  float a=C*cos(rad);
  float b=C*sin(rad);
  float l_=L+.3963377774*a+.2158037573*b;
  float m_=L-.1055613458*a-.0638541728*b;
  float s_=L-.0894841775*a-1.2914855480*b;
  float l=l_*l_*l_;
  float m=m_*m_*m_;
  float s=s_*s_*s_;
  vec3 lin=clamp(vec3(
    4.0767416621*l-3.3077115913*m+.2309699292*s,
    -1.2684380046*l+2.6097574011*m-.3413193965*s,
    -.0041960863*l-.7034186147*m+1.7076147010*s
  ),vec3(0.),vec3(1.));
  vec3 lo=lin*12.92;
  vec3 hi=1.055*pow(max(lin,vec3(.0031308)),vec3(1./2.4))-.055;
  return mix(lo,hi,step(vec3(.0031308),lin));
}
// Comma brand.25 #e1f9ff -> 50 #b8ddff -> 100 #8cbfff -> 200 #619eff -> 300 #3b7cff -> 400 #205bff -> 500 #1040f2,
// interpolated in OKLCH (L, C, H). Specular ridges lift L toward ice cyan and ease C.
vec3 wb_brand_oklch(float s,float lift){
  float x=clamp(s,0.,1.)*6.;
  vec3 k0=vec3(.9664,.0264,214.4);
  vec3 k1=vec3(.8822,.0612,246.3);
  vec3 k2=vec3(.7934,.1064,254.5);
  vec3 k3=vec3(.7021,.1565,259.3);
  vec3 k4=vec3(.6172,.2065,262.3);
  vec3 k5=vec3(.5478,.2497,264.2);
  vec3 k6=vec3(.4889,.2645,264.6);
  vec3 lch;
  if(x<1.){lch=mix(k0,k1,x);}
  else if(x<2.){lch=mix(k1,k2,x-1.);}
  else if(x<3.){lch=mix(k2,k3,x-2.);}
  else if(x<4.){lch=mix(k3,k4,x-3.);}
  else if(x<5.){lch=mix(k4,k5,x-4.);}
  else{lch=mix(k5,k6,x-5.);}
  float L=clamp(lch.x+lift*.14,0.,.985);
  float C=lch.y*(1.-lift*.28);
  return wb_oklch_to_srgb(L,C,lch.z);
}
vec4 img_at(vec2 q){
  q=clamp(q,0.,1.);
  return texture2D(u_img,mix(u_p[2].zw,u_p[3].xy,q));
}
vec3 over_checker(vec4 c,vec2 uv,float dark){
  vec2 cell=floor(uv*u_p[3].zw);
  float odd=mod(cell.x+cell.y,2.);
  vec3 a=dark<.5?vec3(1.):vec3(.165,.169,.184);
  vec3 b=dark<.5?vec3(.949,.949,.957):vec3(.196,.200,.220);
  return mix(a,b,odd)*(1.-c.a)+c.rgb;
}
vec3 frost(vec3 nrm,float hgt,vec3 bg,float dark){
  float dif=dot(nrm,normalize(vec3(-.32,-.52,.79)));
  return dark<.5
    ?mix(bg,vec3(.915,.922,.942),.52)+vec3((hgt-.5)*.11+dif*.045-.035)
    :mix(bg,vec3(.165,.173,.2),.6)+vec3((hgt-.5)*.075+dif*.035);
}
vec3 skeleton(vec2 uv,vec3 nrm,float hgt,float t,float seed,vec3 bg,float dark,float waveAmt){
  vec3 frosted=frost(nrm,hgt,bg,dark);
  float rim=pow(1.-nrm.z,1.8);
  vec3 col=frosted;
  if(waveAmt>.001){
    float cyc=fract((t+seed*2.8)/2.8);
    float usw=clamp(cyc/.8,0.,1.);
    float eu=usw*usw*(3.-2.*usw);
    float wy=mix(1.42,-.44,eu);
    float wd=(uv.y-wy)+nrm.x*.065+(hgt-.5)*.13;
    float env=exp(-(wd*wd)/(.29*.29))*smoothstep(0.,.12,usw)*(1.-smoothstep(.84,1.,usw))*waveAmt;
    if(env>.001){
      vec3 L=normalize(vec3(.24*sin(t*.7180784),clamp(wy-uv.y,-.6,.6)-.22,.78));
      vec3 Hv=normalize(L+vec3(0.,0.,1.));
      float spec=pow(max(dot(nrm,Hv),0.),8.);
      if(dark<.5){
        float sp=clamp(.12+eu*.56-wd*.55+(nrm.x*.48-nrm.y*.36)*.32+(uv.x-.5)*.12,0.,.80);
        vec3 pl=wb_brand_oklch(sp,.35+.65*spec);
        float aw=env*(.48+.24*spec+.14*rim);
        col=mix(frosted,pl,clamp(aw,0.,.72))+vec3(.03,.045,.06)*spec*env;
      }else{
        float sp=clamp(.92-eu*.55+wd*.55-(nrm.x*.45-nrm.y*.35)*.30,.12,1.);
        vec3 pd=wb_brand_oklch(sp,.20+.80*spec);
        col=frosted+pd*(env*(.36+.28*spec+.16*rim))*(1.-frosted*.45);
      }
    }
  }
  col+=(dark<.5?.035:.028)*rim*wb_brand_oklch(.16+.32*hgt,.25);
  return col;
}
${MEDIA_PLACEHOLDER_GLSL}
void main(){
  vec2 uv=v_uv;
  float t=u_p[0].x;
  float mode=u_p[0].y;
  float rp=clamp(u_p[0].z,0.,1.);
  float aspect=u_p[0].w;
  vec3 bg=u_p[1].xyz;
  float dark=u_p[1].w;
  float seed=u_p[2].x;
  float reduced=u_p[2].y;
  vec2 auv=vec2(uv.x*aspect,uv.y);
  if(aspect>1.)auv/=sqrt(aspect);
  vec2 p1=auv*.78+vec2(t*.055+seed*1.7,-t*.072+seed*.9);
  vec2 p2=auv*1.38+vec2(-t*.042+seed*2.3+.37,-t*.058+seed*1.4+.61);
  vec3 nh1=wb_sample_nh(p1);
  vec3 nh2=wb_sample_nh(p2);
  vec2 nxy=nh1.xy*.62+nh2.xy*.38;
  vec3 nrm=normalize(vec3(nxy,sqrt(max(.08,1.-dot(nxy,nxy)))));
  float hgt=nh1.z*.68+nh2.z*.32;
  if(mode>1.5){
    gl_FragColor=ml_video(uv,u_p[2].zw,t,rp,frost(nrm,hgt,bg,dark),nrm,hgt,dark,reduced);
    return;
  }
  if(mode<.5){
    gl_FragColor=vec4(clamp(skeleton(uv,nrm,hgt,t,seed,bg,dark,1.-reduced),0.,1.),1.);
    return;
  }
  if(reduced>.5){
    vec3 still=skeleton(uv,nrm,hgt,t,seed,bg,dark,0.);
    vec3 im=over_checker(img_at(uv),uv,dark);
    gl_FragColor=vec4(clamp(mix(still,im,rp),0.,1.),1.);
    return;
  }
  vec3 frosted=skeleton(uv,nrm,hgt,t,seed,bg,dark,1.-smoothstep(0.,.3,rp));
  float pe=1.-pow(1.-rp,2.35);
  float wy=mix(1.3,-.42,pe);
  float d=(uv.y-wy)+nrm.x*.055+(hgt-.5)*.095;
  float revealed=smoothstep(-.18,.14,d);
  float fin=smoothstep(0.,.1,rp);
  float crest=exp(-(d*d)/(.23*.23))*fin*(1.-smoothstep(.8,1.,rp));
  float dv=d+.03;
  float veil=exp(-(dv*dv)/(.28*.28))*fin*(1.-smoothstep(.76,1.,rp));
  vec3 base=frosted;
  if(revealed>=.002){
    float blur=(1.-smoothstep(-.02,.3,d))*.02*smoothstep(-.25,.05,d)+crest*.011;
    vec4 c;
    if(blur<.001&&crest<.002){
      c=img_at(uv);
    }else{
      vec2 refr=nrm.xy*(.022*crest+.01*(1.-revealed)*smoothstep(-.32,0.,d));
      vec2 q=uv+refr;
      vec2 o=vec2(blur*.7071/aspect,blur*.7071);
      c=img_at(q)*.36+(img_at(q+o)+img_at(q-o)+img_at(q+vec2(o.x,-o.y))+img_at(q+vec2(-o.x,o.y)))*.16;
      if(crest>.002){
        vec2 ch=nrm.xy*.0075*crest;
        vec3 fr=vec3(img_at(q+ch).r,c.g,img_at(q-ch).b);
        c.rgb=mix(c.rgb,fr,crest*.85);
      }
    }
    base=mix(frosted,over_checker(c,uv,dark),revealed);
  }
  vec3 col=base;
  if(veil>.001){
    vec3 L=normalize(vec3(.2,clamp(wy-uv.y,-.5,.5)-.25,.8));
    float spec=pow(max(dot(nrm,normalize(L+vec3(0.,0.,1.))),0.),7.);
    if(dark<.5){
      float sp=clamp(.10+pe*.62-dv*.62+(nrm.x*.45-nrm.y*.35)*.32+(uv.x-.5)*.12,0.,.82);
      vec3 vc=wb_brand_oklch(sp,.30+.70*spec);
      col=mix(base,vc,clamp(veil*(.72+.20*spec),0.,.86));
    }else{
      float sp=clamp(.92-pe*.58+dv*.58-(nrm.x*.45-nrm.y*.35)*.30,.08,1.);
      vec3 vd=wb_brand_oklch(sp,.25+.75*spec);
      col=base+vd*(veil*(.50+.28*spec))*(1.-base*.45);
    }
  }
  gl_FragColor=vec4(clamp(col,0.,1.),1.);
}`;

interface AtlasSlot {
  frame: number;
  mode: SkeletonMode;
  x: number;
  y: number;
  drawW: number;
  drawH: number;
}

interface ImageTexture {
  image: SkeletonImageSource;
  texture: WebGLTexture;
}

type GL = WebGLRenderingContext | WebGL2RenderingContext;

interface GpuState {
  canvas: HTMLCanvasElement;
  gl: GL;
  program: WebGLProgram;
  buffer: WebGLBuffer;
  normalTex: WebGLTexture;
  uParams: WebGLUniformLocation | null;
  uScale: WebGLUniformLocation | null;
}

/** The light/dark frosted base tone (spec §3), for fallbacks and flat tiny cards. */
export function frostedBaseRgb(
  bg: readonly [number, number, number],
  isDark: boolean
): [number, number, number] {
  const target = isDark ? [0.165, 0.173, 0.2] : [0.915, 0.922, 0.942];
  const k = isDark ? 0.6 : 0.52;
  return [
    bg[0] + (target[0]! - bg[0]) * k,
    bg[1] + (target[1]! - bg[1]) * k,
    bg[2] + (target[2]! - bg[2]) * k,
  ];
}

function hexToRgb01(hex: string): [number, number, number] {
  const m = /^#?([0-9a-f]{6})$/i.exec(hex.trim());
  const v = m ? Number.parseInt(m[1]!, 16) : 0xefeff2;
  return [((v >> 16) & 255) / 255, ((v >> 8) & 255) / 255, (v & 255) / 255];
}

function rgbCss(c: readonly [number, number, number], alpha = 1): string {
  const r = Math.round(Math.min(1, Math.max(0, c[0])) * 255);
  const g = Math.round(Math.min(1, Math.max(0, c[1])) * 255);
  const b = Math.round(Math.min(1, Math.max(0, c[2])) * 255);
  return alpha >= 1 ? `rgb(${r}, ${g}, ${b})` : `rgba(${r}, ${g}, ${b}, ${alpha})`;
}

// Comma brand.25..400 stops, as CSS for the Canvas2D fallback.
const BRAND_CSS = [
  "225, 249, 255",
  "184, 221, 255",
  "140, 191, 255",
  "97, 158, 255",
  "59, 124, 255",
  "32, 91, 255",
];

/** jsdom has a canvas element but no context implementation; skip it so tests stay quiet. */
function canDraw(): boolean {
  return (
    typeof document !== "undefined" &&
    !(typeof navigator !== "undefined" && /jsdom/i.test(navigator.userAgent))
  );
}

function defaultCreateCanvas(): HTMLCanvasElement | null {
  return canDraw() ? document.createElement("canvas") : null;
}

/** The frosted tone a card rests on, for a ground with nothing drawn on it yet. */
export function skeletonGround(bgHex: string, isDark: boolean): string {
  return rgbCss(frostedBaseRgb(hexToRgb01(bgHex), isDark));
}

export class WhiteboardSkeletonShader {
  private readonly onReady: (() => void) | undefined;
  private readonly createCanvas: () => HTMLCanvasElement | null;
  private readonly shown: HTMLCanvasElement | undefined;
  private readonly flat: boolean;
  private gl: GL | null = null;
  private gpu: GpuState | null = null;
  private gpuTried = false;
  private normalReady = false;
  private disposed = false;
  private readonly params = new Float32Array(16);
  private readonly images = new Map<string, ImageTexture>();
  private readonly usedThisFrame = new Set<string>();
  private readonly slots = new Map<string, AtlasSlot>();
  private readonly allocPos = { x: 0, y: 0 };
  private frameId = 0;
  private frameStart = 0;
  private packX = 0;
  private packY = 0;
  private packRowH = 0;
  private atlasFull = false;
  private bg: [number, number, number] = [0.937, 0.937, 0.949];
  private isDark = false;
  private frostedCss = "rgb(233, 234, 238)";
  private readonly counters: SkeletonShaderStats = {
    gpuDraws: 0,
    fallbackDraws: 0,
    canvasResizes: 0,
    imageUploads: 0,
    liveImageTextures: 0,
  };

  constructor(options: WhiteboardSkeletonShaderOptions = {}) {
    this.onReady = options.onReady;
    this.shown = options.canvas;
    this.flat = options.flat === true;
    const { canvas } = options;
    this.createCanvas =
      options.createCanvas ??
      (canvas ? () => (canDraw() ? canvas : null) : defaultCreateCanvas);
  }

  /** True once the WebGL program and the normal map are ready. */
  get isGpuActive(): boolean {
    return this.gpu !== null && this.normalReady;
  }

  get stats(): Readonly<SkeletonShaderStats> {
    this.counters.liveImageTextures = this.images.size;
    return this.counters;
  }

  /** Sets the canvas ground for this frame's cards. */
  beginFrame(bgHex: string, isDark: boolean): void {
    this.bg = hexToRgb01(bgHex);
    this.isDark = isDark;
    this.frostedCss = rgbCss(frostedBaseRgb(this.bg, isDark));
    this.usedThisFrame.clear();
    this.atlasFull = false;
    this.resetAtlas();
    this.frameStart = this.frameId;
  }

  /** Deletes the reveal textures of cards not drawn in reveal this frame. */
  endFrame(): void {
    for (const [id, slot] of this.slots) {
      if (slot.frame < this.frameStart) this.slots.delete(id);
    }
    if (this.images.size === 0) return;
    for (const [id, entry] of this.images) {
      if (!this.usedThisFrame.has(id)) {
        this.gpu?.gl.deleteTexture(entry.texture);
        this.images.delete(id);
      }
    }
  }

  /**
   * Renders a card into the atlas ahead of drawing, so that every card of a
   * frame is drawn by GL first and copied after: one GL-to-2D synchronisation
   * per frame instead of one per card. Cards that do not fit render on demand.
   */
  prepare(p: SkeletonDrawParams): void {
    if (this.disposed || this.atlasFull) return;
    if (p.w < SKELETON_MIN_SHADED_PX || p.h < SKELETON_MIN_SHADED_PX) return;
    const mode = drawableMode(p);
    if (mode === 1) this.usedThisFrame.add(p.nodeId);
    const gpu = this.ensureGpu();
    if (!gpu || !this.normalReady || gpu.gl.isContextLost()) return;
    if (!this.renderSlot(gpu, p, mode)) this.atlasFull = true;
  }

  /** Draws one card into `ctx` (caller clips to the card's shape). */
  draw(ctx: CanvasRenderingContext2D, p: SkeletonDrawParams): void {
    if (this.disposed) return;
    if (p.w < SKELETON_MIN_SHADED_PX || p.h < SKELETON_MIN_SHADED_PX) {
      ctx.fillStyle = this.frostedCss;
      ctx.fillRect(p.x, p.y, p.w, p.h);
      return;
    }
    const mode = drawableMode(p);
    if (mode === 1) this.usedThisFrame.add(p.nodeId);
    const gpu = this.ensureGpu();
    if (gpu && this.normalReady && !gpu.gl.isContextLost()) {
      let slot: AtlasSlot | null = this.slots.get(p.nodeId) ?? null;
      const size = skeletonRenderSize(p.w, p.h, p.dpr, mode);
      if (
        !slot ||
        slot.frame !== this.frameId ||
        slot.mode !== mode ||
        slot.drawW !== size.drawW ||
        slot.drawH !== size.drawH
      ) {
        slot = this.renderSlot(gpu, p, mode);
        if (!slot) {
          // Atlas full: what is already copied may be overwritten.
          this.resetAtlas();
          slot = this.renderSlot(gpu, p, mode);
        }
      }
      if (slot) {
        this.blit(ctx, gpu.canvas, slot, p);
        this.counters.gpuDraws += 1;
        return;
      }
    }
    this.drawFallback(ctx, p, mode);
    this.counters.fallbackDraws += 1;
  }

  /** True once the browser took the GL context back; it draws no more. */
  get isLost(): boolean {
    return this.gl?.isContextLost() === true;
  }

  /** True when the page has WebGL but it does not run this shader: a canvas once GL's draws nothing else. */
  get isUnfit(): boolean {
    return this.gl !== null && this.gpu === null && !this.disposed && !this.isLost;
  }

  /**
   * Draws one card over the whole of the shown canvas (`options.canvas`), whose
   * pixels are the ones rendered. False while there is nothing to draw it with.
   */
  paint(p: SkeletonDrawParams, bgHex: string, isDark: boolean): boolean {
    const canvas = this.shown;
    if (this.disposed || !canvas) return false;
    this.beginFrame(bgHex, isDark);
    const mode = drawableMode(p);
    if (mode === 1) this.usedThisFrame.add(p.nodeId);
    const gpu = this.ensureGpu();
    if (gpu && (!this.normalReady || this.isLost)) return false;
    const { drawW, drawH } = skeletonRenderSize(p.w, p.h, p.dpr, mode);
    if (canvas.width !== drawW || canvas.height !== drawH) {
      canvas.width = drawW;
      canvas.height = drawH;
      this.counters.canvasResizes += 1;
    }
    if (gpu) {
      if (!this.render(gpu, p, mode, 0, 0, drawW, drawH, 0)) return false;
      this.counters.gpuDraws += 1;
    } else {
      const ink = canDraw() ? canvas.getContext("2d") : null;
      if (!ink) return false;
      ink.setTransform(drawW / p.w, 0, 0, drawH / p.h, 0, 0);
      ink.clearRect(0, 0, p.w, p.h);
      this.drawFallback(ink, p, mode);
      this.counters.fallbackDraws += 1;
    }
    this.endFrame();
    return true;
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    const { gl, gpu } = this;
    this.gl = null;
    this.gpu = null;
    if (!gl) return;
    for (const entry of this.images.values()) gl.deleteTexture(entry.texture);
    this.images.clear();
    this.slots.clear();
    if (gpu) {
      gl.deleteTexture(gpu.normalTex);
      gl.deleteBuffer(gpu.buffer);
      gl.deleteProgram(gpu.program);
    }
    gl.getExtension("WEBGL_lose_context")?.loseContext();
  }

  // ---------------------------------------------------------------------------

  private ensureGpu(): GpuState | null {
    if (this.gpuTried) return this.gpu;
    this.gpuTried = true;
    if (this.flat) return null;
    const canvas = this.createCanvas();
    if (!canvas) return null;
    if (!this.shown) {
      canvas.width = SKELETON_ATLAS_PX;
      canvas.height = SKELETON_ATLAS_PX;
      this.counters.canvasResizes += 1;
    }
    const attrs: WebGLContextAttributes = {
      alpha: true,
      antialias: false,
      depth: false,
      stencil: false,
      premultipliedAlpha: true,
      preserveDrawingBuffer: !this.shown,
    };
    let gl: GL | null = null;
    try {
      gl =
        (canvas.getContext("webgl2", attrs) as WebGL2RenderingContext | null) ??
        (canvas.getContext("webgl", attrs) as WebGLRenderingContext | null);
    } catch {
      gl = null;
    }
    if (!gl) return null;
    this.gl = gl;
    const program = linkProgram(gl);
    const buffer = gl.createBuffer();
    const normalTex = gl.createTexture();
    if (!program || !buffer || !normalTex) return null;
    gl.useProgram(program);
    gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
    gl.bufferData(
      gl.ARRAY_BUFFER,
      new Float32Array([-1, -1, 3, -1, -1, 3]),
      gl.STATIC_DRAW
    );
    const loc = gl.getAttribLocation(program, "a_p");
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    gl.uniform1i(gl.getUniformLocation(program, "u_nmap"), 0);
    gl.uniform1i(gl.getUniformLocation(program, "u_img"), 1);
    gl.disable(gl.BLEND);
    gl.disable(gl.DEPTH_TEST);
    gl.enable(gl.SCISSOR_TEST);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, normalTex);
    setLinearClamp(gl);
    // A 1-texel flat normal until the map decodes (the 2D fallback draws meanwhile).
    gl.texImage2D(
      gl.TEXTURE_2D,
      0,
      gl.RGBA,
      1,
      1,
      0,
      gl.RGBA,
      gl.UNSIGNED_BYTE,
      new Uint8Array([128, 128, 128, 255])
    );
    this.gpu = {
      canvas,
      gl,
      program,
      buffer,
      normalTex,
      uParams: gl.getUniformLocation(program, "u_p"),
      uScale: gl.getUniformLocation(program, "u_s"),
    };
    this.loadNormalMap();
    return this.gpu;
  }

  private loadNormalMap(): void {
    if (typeof Image === "undefined") return;
    const img = new Image();
    const onLoad = (): void => {
      const gpu = this.gpu;
      if (!gpu || this.disposed) return;
      const { gl } = gpu;
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, gpu.normalTex);
      gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
      gl.pixelStorei(gl.UNPACK_COLORSPACE_CONVERSION_WEBGL, gl.NONE);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, img);
      this.normalReady = true;
      this.onReady?.();
    };
    img.addEventListener("load", onLoad, { once: true });
    img.src = WHITEBOARD_NORMAL_MAP_PNG_DATA_URL;
  }

  private imageTexture(gpu: GpuState, p: SkeletonDrawParams): WebGLTexture | null {
    const image = p.image;
    if (!image) return null;
    const { gl } = gpu;
    const cached = this.images.get(p.nodeId);
    if (cached && cached.image === image) return cached.texture;
    const texture = cached?.texture ?? gl.createTexture();
    if (!texture) return null;
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, texture);
    setLinearClamp(gl);
    // Premultiplied, so the soft-focus taps never pull black from transparent pixels.
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    gl.pixelStorei(gl.UNPACK_COLORSPACE_CONVERSION_WEBGL, gl.BROWSER_DEFAULT_WEBGL);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, image);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    this.images.set(p.nodeId, { image, texture });
    this.counters.imageUploads += 1;
    return texture;
  }

  /** Renders a card into a free atlas slot (one GL draw, no copy yet). */
  private renderSlot(
    gpu: GpuState,
    p: SkeletonDrawParams,
    mode: SkeletonMode
  ): AtlasSlot | null {
    const { drawW, drawH } = skeletonRenderSize(p.w, p.h, p.dpr, mode);
    const pos = this.allocate(drawW + 2, drawH + 2);
    if (!pos || !this.render(gpu, p, mode, pos.x, pos.y, drawW, drawH, 1)) return null;
    let slot = this.slots.get(p.nodeId);
    if (!slot) {
      slot = { frame: 0, mode: 0, x: 0, y: 0, drawW: 0, drawH: 0 };
      this.slots.set(p.nodeId, slot);
    }
    slot.frame = this.frameId;
    slot.mode = mode;
    // Source rect in canvas (top-left) pixels: the slot's inner area, past its 1px guard.
    slot.x = pos.x + 1;
    slot.y = SKELETON_ATLAS_PX - (pos.y + 1 + drawH);
    slot.drawW = drawW;
    slot.drawH = drawH;
    return slot;
  }

  /** Draws a card at (`x`, `y`), with `guard` px more of it on each side. False without its image. */
  private render(
    gpu: GpuState,
    p: SkeletonDrawParams,
    mode: SkeletonMode,
    x: number,
    y: number,
    drawW: number,
    drawH: number,
    guard: number
  ): boolean {
    const { gl } = gpu;
    if (mode === 1) {
      const tex = this.imageTexture(gpu, p);
      if (!tex) return false;
      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, tex);
    }
    const u = this.params;
    u[0] = p.reducedMotion ? 0 : (p.nowMs / 1000) % SKELETON_CLOCK_WRAP_S;
    u[1] = mode;
    u[2] = mode !== 0 ? Math.min(1, Math.max(0, p.revealP)) : 0;
    u[3] = Math.min(4, Math.max(0.25, p.w / Math.max(p.h, 1)));
    u[4] = this.bg[0];
    u[5] = this.bg[1];
    u[6] = this.bg[2];
    u[7] = this.isDark ? 1 : 0;
    u[8] = skeletonSeed(p.nodeId);
    u[9] = p.reducedMotion ? 1 : 0;
    u[10] = p.crop.u0;
    u[11] = p.crop.v0;
    u[12] = p.crop.u1;
    u[13] = p.crop.v1;
    u[14] = p.w / 8;
    u[15] = p.h / 8;
    if (mode === SKELETON_MODE.video) {
      // The placeholder and the message that takes its place are two cards of
      // one motion: no seed of their own.
      u[8] = 0;
      u[10] = p.w;
      u[11] = p.h;
    }
    gl.uniform4fv(gpu.uParams, u);
    const w = drawW + 2 * guard;
    const h = drawH + 2 * guard;
    gl.uniform4f(gpu.uScale, w / drawW, h / drawH, guard / drawW, guard / drawH);
    gl.viewport(x, y, w, h);
    gl.scissor(x, y, w, h);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    return true;
  }

  /** Shelf-packs a `w × h` region (GL coordinates, origin bottom-left) for this frame. */
  private allocate(w: number, h: number): { x: number; y: number } | null {
    const size = SKELETON_ATLAS_PX;
    if (w > size || h > size) return null;
    if (this.packX + w > size) {
      this.packX = 0;
      this.packY += this.packRowH;
      this.packRowH = 0;
    }
    if (this.packY + h > size) return null;
    this.allocPos.x = this.packX;
    this.allocPos.y = this.packY;
    this.packX += w;
    this.packRowH = Math.max(this.packRowH, h);
    return this.allocPos;
  }

  /** Starts the atlas over; slots rendered but not yet copied this frame render again. */
  private resetAtlas(): void {
    this.packX = 0;
    this.packY = 0;
    this.packRowH = 0;
    this.frameId += 1;
  }

  private blit(
    ctx: CanvasRenderingContext2D,
    canvas: HTMLCanvasElement,
    slot: AtlasSlot,
    p: SkeletonDrawParams
  ): void {
    const smoothing = ctx.imageSmoothingEnabled;
    ctx.imageSmoothingEnabled = true;
    ctx.drawImage(canvas, slot.x, slot.y, slot.drawW, slot.drawH, p.x, p.y, p.w, p.h);
    ctx.imageSmoothingEnabled = smoothing;
  }

  /** Canvas2D stand-in: frosted tone, a rising brand-blue band, and a fade-in of the image. */
  private drawFallback(
    ctx: CanvasRenderingContext2D,
    p: SkeletonDrawParams,
    mode: SkeletonMode
  ): void {
    const { x, y, w, h } = p;
    if (mode === SKELETON_MODE.video) {
      this.drawMediaFallback(ctx, p);
      return;
    }
    ctx.fillStyle = this.frostedCss;
    ctx.fillRect(x, y, w, h);
    const t = p.nowMs / 1000;
    let waveY: number;
    let strength: number;
    if (mode === 0) {
      if (p.reducedMotion) return;
      const cyc =
        ((((t + skeletonSeed(p.nodeId) * WAVE_PERIOD_S) / WAVE_PERIOD_S) % 1) + 1) % 1;
      const sw = Math.min(1, cyc / 0.8);
      const eu = sw * sw * (3 - 2 * sw);
      waveY = 1.42 + (-0.44 - 1.42) * eu;
      strength = smoothstep(0, 0.12, sw) * (1 - smoothstep(0.84, 1, sw));
    } else {
      const rp = Math.min(1, Math.max(0, p.revealP));
      const pe = p.reducedMotion ? rp : revealEase(rp);
      if (p.image) {
        ctx.save();
        ctx.globalAlpha *= pe;
        const iw = Math.max(1, p.imageWidth);
        const ih = Math.max(1, p.imageHeight);
        ctx.drawImage(
          p.image,
          p.crop.u0 * iw,
          p.crop.v0 * ih,
          Math.max(1, (p.crop.u1 - p.crop.u0) * iw),
          Math.max(1, (p.crop.v1 - p.crop.v0) * ih),
          x,
          y,
          w,
          h
        );
        ctx.restore();
      }
      if (p.reducedMotion) return;
      waveY = 1.3 + (-0.42 - 1.3) * pe;
      strength = smoothstep(0, 0.1, rp) * (1 - smoothstep(0.76, 1, rp));
    }
    if (strength <= 0.001) return;
    const band = 0.3;
    const top = y + (waveY - band) * h;
    const bottom = y + (waveY + band) * h;
    const grad = ctx.createLinearGradient(0, bottom, 0, top);
    const alpha = (this.isDark ? 0.32 : 0.5) * strength;
    grad.addColorStop(0, `rgba(${BRAND_CSS[0]}, 0)`);
    for (let i = 1; i < BRAND_CSS.length - 1; i++) {
      const edge = Math.sin((Math.PI * i) / (BRAND_CSS.length - 1));
      grad.addColorStop(
        i / (BRAND_CSS.length - 1),
        `rgba(${BRAND_CSS[i]}, ${alpha * edge})`
      );
    }
    grad.addColorStop(1, `rgba(${BRAND_CSS[BRAND_CSS.length - 1]}, 0)`);
    ctx.fillStyle = grad;
    ctx.fillRect(x, y, w, h);
  }

  /** Canvas2D stand-in of a video placeholder: frosted tone, a band passing across, uncovered in the same direction. */
  private drawMediaFallback(
    ctx: CanvasRenderingContext2D,
    p: SkeletonDrawParams
  ): void {
    const { x, y, w, h } = p;
    // off at once, to rest at its end, as `ml_gone`
    const land = smoothstep(0, 1, 1 - Math.pow(1 - Math.min(1, p.revealP), 1.7));
    if (land >= 1) return;
    const left = x + w * land;
    ctx.fillStyle = this.frostedCss;
    ctx.fillRect(left, y, x + w - left, h);
    if (p.reducedMotion) return;
    const at = (((p.nowMs / 1000) % MEDIA_PERIOD_S) / MEDIA_PERIOD_S) * 1.75 - 0.2;
    const band = ctx.createLinearGradient(x + (at - 0.4) * w, 0, x + (at + 0.1) * w, 0);
    band.addColorStop(0, `rgba(${BRAND_CSS[2]}, 0)`);
    band.addColorStop(0.75, `rgba(${BRAND_CSS[2]}, ${this.isDark ? 0.3 : 0.5})`);
    band.addColorStop(1, `rgba(${BRAND_CSS[2]}, 0)`);
    ctx.fillStyle = band;
    ctx.fillRect(left, y, x + w - left, h);
  }
}

/** A reveal whose image is not there yet still shows the image being made. */
function drawableMode(p: SkeletonDrawParams): SkeletonMode {
  return p.mode === SKELETON_MODE.reveal && !p.image ? SKELETON_MODE.image : p.mode;
}

function smoothstep(a: number, b: number, x: number): number {
  const t = Math.min(1, Math.max(0, (x - a) / (b - a)));
  return t * t * (3 - 2 * t);
}

function setLinearClamp(gl: GL): void {
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
}

function linkProgram(gl: GL): WebGLProgram | null {
  const compile = (type: number, src: string): WebGLShader | null => {
    const sh = gl.createShader(type);
    if (!sh) return null;
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      gl.deleteShader(sh);
      return null;
    }
    return sh;
  };
  const vs = compile(gl.VERTEX_SHADER, VERTEX);
  const fs = compile(gl.FRAGMENT_SHADER, FRAGMENT);
  const program = gl.createProgram();
  if (!vs || !fs || !program) return null;
  gl.attachShader(program, vs);
  gl.attachShader(program, fs);
  gl.linkProgram(program);
  gl.deleteShader(vs);
  gl.deleteShader(fs);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    gl.deleteProgram(program);
    return null;
  }
  return program;
}
