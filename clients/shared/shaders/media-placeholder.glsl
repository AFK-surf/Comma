// How a video looks while it is being made, and how it gives way to the real thing. The one source of
// both clients' shaders: `node clients/pion/scripts/gen-media-placeholder-shader.mjs` writes it into the Web's
// (`mediaPlaceholderShader.generated.ts`) and Pion's (`media_placeholder_made.pion`). It is a part of the skeleton
// shader (`skeletonShader.ts`, `whiteboard_skeleton.pion`), whose `wb_brand_oklch` and frosted ground it uses, in the
// subset GLSL ES 1.00, 3.00 and Invar's portable shaders share.
//
// - Video: ribs of fluted glass, each showing the same moving light a moment later than the rib before it, as frames
//   of one shot. A pass from left to right wakes them.
// - Uncovering is one soft edge across the whole height, without a step, off at once and at rest at its end. What stands
//   on the card goes before the card does: the glass flattens until its light runs on unbroken.
//
// `size`: the card in layout pixels. `t`: seconds. `land`: 0 while the medium is
// being made, then 0 to 1 as it is uncovered from left to right. `still` (0 or 1): reduced motion, one frame that does
// not depend on `t`. The color is premultiplied: what is uncovered is transparent.

// Seconds from one pass of light to the next.
const float ML_PERIOD = 1.6;
// How far the light goes in that time, in card widths: more than one, so the card rests between two passes.
const float ML_TRAVEL = 1.75;
// How wide the edge of what is uncovered is, and how far ahead of it the card is bare, in card widths.
const float ML_SOFT = 0.42;
const float ML_BARE = 0.36;

// How much of the card (`ahead` 0) or of what stands on it (`ahead` ML_BARE) is gone at `x`.
float ml_gone(float land,float x,float ahead){
  // off at once, to rest at its end
  float s=1.0-pow(1.0-land,1.7);
  float e=s*s*(3.0-2.0*s);
  return smoothstep(0.0,ML_SOFT,e*(1.0+ML_SOFT+ahead)-x);
}
float ml_sq(float x){return x*x;}
// How far the latest pass is past `x`, in card widths: from -0.40, just before it comes, to 1.35, long after.
float ml_age(float beat,float x){
  float a=beat*ML_TRAVEL-0.20-x+0.40;
  return a-floor(a/ML_TRAVEL)*ML_TRAVEL-0.40;
}
// The brand's light over `base`: `amt` of it, `tone` 0 (ice) to 1 (deep), whiter with `spec`.
vec3 ml_light(vec3 base,float amt,float tone,float spec,float dark){
  if(dark<0.5){
    vec3 c=wb_brand_oklch(clamp(tone,0.0,0.8),0.25+0.35*spec);
    return mix(base,c,clamp(amt,0.0,0.80));
  }
  vec3 c=wb_brand_oklch(clamp(1.0-tone,0.1,1.0),0.2+0.6*spec);
  return base+c*amt*0.70*(1.0-base*0.45);
}
vec4 ml_video(vec2 uv,vec2 size,float t,float land,vec3 base,vec3 nrm,float hgt,float dark,float still){
  float plain=ml_gone(land,uv.x,ML_BARE);
  float glass=1.0-plain;
  float n=clamp(floor(size.x/48.0+0.5),4.0,12.0);
  float gx=uv.x*n;
  float i=min(floor(gx),n-1.0);
  float f=gx-i;
  float c=(f*2.0-1.0)*glass;
  // where the light is seen from: one place for a whole rib, its own for every point of flat glass
  float u=mix((i+0.5)/n,uv.x,plain);
  float beat=mix(t/ML_PERIOD,0.62,still);
  // one light, each rib a moment later than the one before it
  float y=0.52-0.27*sin(6.2831853*(beat-u*0.85));
  // how far the pass of light is past this rib (ML_TRAVEL card widths from one pass to the next)
  float age=ml_age(beat,u+c*0.10/n);
  float wake=smoothstep(-0.11,0.04,age)*exp(-max(0.0,age-0.04)/0.32)
    *(1.0-smoothstep(0.90,1.35,age));
  wake=mix(0.16+0.84*wake,0.45,still);
  float dy=uv.y-y+(hgt-0.5)*0.20+nrm.y*0.05+c*0.05;
  float core=exp(-ml_sq(dy)/(0.125*0.125));
  float halo=exp(-ml_sq(dy)/(0.29*0.29));
  float amt=(0.36*core+0.56*halo)*(1.0-0.42*c*c)*wake;
  vec3 lit=ml_light(base,amt,0.62-0.44*core+0.50*max(0.0,dy),core*wake,dark);
  // each rib a shallow cylinder: light on its left shoulder, shade on its right, a groove between two
  float groove=(1.0-smoothstep(0.0,1.5,min(f,1.0-f)*size.x/n))*glass;
  float bend=c*c*c;
  lit-=(dark<0.5?vec3(0.034,0.030,0.020):vec3(0.028))*max(bend,0.0);
  lit+=(dark<0.5?vec3(0.040):vec3(0.034,0.038,0.050))*max(-bend,0.0)*(0.5+amt);
  lit-=groove*(dark<0.5?0.028:0.030);
  float a=1.0-ml_gone(land,uv.x,0.0);
  return vec4(clamp(lit,0.0,1.0)*a,a);
}
