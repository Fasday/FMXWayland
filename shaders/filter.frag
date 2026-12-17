#version 450
#extension GL_GOOGLE_include_directive : require
#include "filter_common.glsl"

// FMX's GL filter surface is bottom-up. Vulkan samples top-down, so directional
// offsets change sign on Y. Preserve FMX's off-centre tap and centre weight.
vec4 gaussian(bool vertical, float width) {
  const float w[10] = float[](0.03887254, 0.0636955872, 0.0625268966,
    0.0606265292, 0.058062654, 0.0549249202, 0.051319249,
    0.0473619401, 0.0431734808, 0.03887254);
  vec2 axis = vertical ? vec2(0,-1) : vec2(1,0);
  vec4 sum = vec4(0);
  for (int i=-9; i<=9; ++i)
    sum += texture(source, uv + axis*(float(i+1)/width)) * w[abs(i)];
  return sum;
}

vec4 glow(bool vertical, bool inner, float width) {
  const float w[8] = float[](0.0988529697, 0.0968955457, 0.0912527889,
    0.082568936, 0.0717819855, 0.0599573553, 0.0481169038, 0.034537863);
  vec2 axis = vertical ? vec2(0,-1) : vec2(1,0);
  float a = 0;
  for (int i=-7; i<=7; ++i)
    a += texture(source, uv + axis*(float(i)/width)).a * w[abs(i)];
  if (!vertical) return vec4(0,0,0,inner ? 1.0-a : a);
  if (inner) a *= texture(target,uv).a;
  return u.p[1]*a;
}

vec4 boxBlur(float stepSize) {
  vec4 sum = 4.0*texture(source,uv);
  for (int i=1; i<=3; ++i) {
    vec2 d = vec2(float(i)*stepSize,0);
    sum += texture(source,uv+d);
    sum += texture(source,uv-d);
    sum += texture(source,uv-d.yx);
    sum += texture(source,uv+d.yx);
  }
  return sum/16.0;
}

vec4 directional(float angle, float amount) {
  float r = angle*0.0174533;
  vec2 stepUV = vec2(-cos(r),sin(r))*(amount/1000.0);
  vec2 pos = uv;
  vec4 sum = vec4(0);
  for (int i=0; i<16; ++i) {
    pos += stepUV;
    sum += texture(source,pos);
  }
  return sum/16.0;
}

vec4 radial(vec2 center, float amount) {
  vec4 sum = vec4(0);
  for (int i=0; i<15; ++i)
    sum += texture(source,center+(uv-center)*(1.0+(amount/50.0)*(float(i)/14.0)));
  return sum/15.0;
}

// FMX GLSL broadcasts the adjusted red channel in both Bloom and Gloom.
float saturated(vec3 c, float amount) {
  float gray = dot(c,vec3(0.30,0.59,0.11));
  return gray + amount*(c.r-gray);
}

vec4 lightEffect(vec4 c, bool gloom) {
  if (c.a == 0.0) return vec4(0);
  vec3 base = c.rgb/c.a;
  if (gloom) base = 1.0-base;
  vec3 bright = clamp((base-0.25)/0.75,0.0,1.0);
  float light = saturated(bright,u.p[2].x)*u.p[0].x;
  float value = saturated(base,u.p[3].x)*u.p[1].x*(1.0-clamp(light,0.0,1.0))+light;
  return vec4(vec3((gloom ? 1.0-value : value)*c.a),c.a);
}

vec3 adjustHue(vec3 c, float amount) {
  float high = max(max(c.r,c.g),c.b);
  float delta = high-min(min(c.r,c.g),c.b);
  if (delta == 0.0) return c;
  vec3 d = (high-c+3.0*delta)/(6.0*delta);
  float h = c.r == high ? d.b-d.g :
    (c.g == high ? (1.0/3.0+d.r)-d.b : (2.0/3.0+d.g)-d.r);
  float sector = (h+0.5*amount)*6.0;
  float f = fract(sector);
  float s = delta/high;
  float low = high*(1.0-s);
  float down = high*(1.0-s*f);
  float up = high*(1.0-s*(1.0-f));
  // Match FMX GLSL's last sector for out-of-range hue as well.
  switch (int(floor(sector))) {
    case 0: return vec3(high,up,low);
    case 1: return vec3(down,high,low);
    case 2: return vec3(low,high,up);
    case 3: return vec3(low,down,high);
    case 4: return vec3(up,low,high);
    default: return vec3(high,low,down);
  }
}

vec4 transformImage(bool perspective) {
  vec3 pos = vec3(perspective ? flipY(uv) : uv,1.0);
  vec2 mapped = vec2(dot(pos,u.p[0].xyz),dot(pos,u.p[1].xyz));
  if (perspective) {
    float z = dot(pos,u.p[2].xyz);
    if (z == 0.0) return vec4(0);
    mapped = flipY(mapped*(1.0/z));
  }
  return sampleClipped(mapped);
}

vec4 swirl(bool banded) {
  vec2 center = flipY(u.p[0].xy);
  vec2 delta = surfaceUV()-center;
  float aspect = banded ? u.p[3].x : u.p[2].x;
  delta.y *= 1.0/aspect;
  float radius = scaledRadius(delta,1.0);
  float strength = u.p[1].x;
  if (banded) {
    float t = fract(radius*u.p[1].x);
    float band = clamp(abs(t-0.625)*8.0-2.0,-1.0,1.0);
    strength = band*u.p[2].x;
  }
  float angle = polarAngle(delta)+strength*radius;
  vec2 pos = flipY(center+radius*vec2(cos(angle),sin(angle)*aspect));
  return banded ? texture(source,pos) : sampleClipped(pos);
}

vec4 lens(int op) {
  vec2 center = u.p[0].xy;
  vec2 delta = uv-center;
  float radius = u.p[1].x;
  float r = scaledRadius(delta,op==31 ? u.p[4].x : u.p[3].x);
  if (op==29) {
    float reach = abs(sin(8.0*radius)*radius)+1e-8;
    float pinch = clamp(1.0-r/reach,0.0,1.0)*u.p[2].x;
    return texture(source,uv-delta*pinch);
  }
  float zoom = op==31 ? u.p[3].x : u.p[2].x;
  vec2 magnified = center+delta/max(zoom,1e-8);
  float blend = step(radius,r);
  if (op==31 && u.p[2].x > radius)
    blend = smoothstep(radius,u.p[2].x,r);
  return texture(source,magnified+blend*(uv-magnified));
}

vec4 ripple() {
  vec2 center = u.p[0].xy;
  vec2 delta = uv-center;
  float r = scaledRadius(delta,u.p[4].x);
  float phase = u.p[2].x*r+u.p[3].x;
  float falloff = clamp(1.0-r,0.0,1.0);
  falloff *= falloff;
  float amplitude = u.p[1].x;
  float distanceToSample = r+amplitude*sin(phase)*falloff;
  vec4 c = texture(source,center+distanceToSample*(delta/max(r,1e-8)));
  c.rgb *= 1.0-0.2*amplitude*(1.0-clamp(cos(phase)*falloff,0.0,1.0));
  return c;
}

vec4 wave(float time, float size) {
  vec2 pos = flipY(uv);
  float a = scaledRadius(pos+vec2(time,0)-0.128,1.0);
  float b = scaledRadius(pos-0.64,1.0);
  float c = scaledRadius(pos+vec2(0,time/7.0)-vec2(0.192,0.64),1.0);
  float offset = (sin(a*size)+sin(b*size)+sin(c*size))/max(size,1e-8);
  return texture(source,uv+vec2(offset,-offset));
}

vec4 wrapImage() {
  // Cubic Bezier curves give the two X bounds at the current scanline.
  float t = 1.0-uv.y;
  float s = 1.0-t;
  vec4 weights = vec4(s*s*s,3.0*t*(s*s),3.0*t*t*s,t*t*t);
  float left = dot(weights,vec4(u.p[0].x,u.p[1].x,u.p[2].x,u.p[3].x));
  float right = dot(weights,vec4(u.p[4].x,u.p[5].x,u.p[6].x,u.p[7].x));
  if (uv.x < left || uv.x > right || right <= left) return vec4(0);
  return texture(source,vec2((uv.x-left)/(right-left),uv.y));
}

vec4 sketch(vec4 c, float brush, bool paper) {
  float d = brush/(paper ? 1000.0 : 100.0);
  // FMX derives both edge masks from the red channel.
  float edge = -4.0*c.r;
  edge += texture(source,uv+vec2(0,d)).r;
  edge += texture(source,uv-vec2(d,0)).r;
  edge += texture(source,uv+vec2(d,0)).r;
  edge += texture(source,uv-vec2(0,d)).r;
  float gray = 1.0-edge;
  if (paper) gray = edge < 0.0 ? 1.0 : dot(c.rgb,vec3(0.3,0.59,0.11));
  return vec4(vec3(gray),c.a);
}

vec4 applyFilter(int op) {
  float a = u.p[0].x, b = u.p[1].x;
  switch (op) {
    case 1: case 2: return gaussian(op==2,max(a,0.00001));
    case 3: case 4: case 5: case 6: return glow((op&1)==0,op>=5,max(a,0.00001));
    case 7: return texture(source,vec2(uv.x,1.0-uv.y))*a*(1.0-clamp(uv.y/max(b,0.00001),0.0,1.0));
    case 8: return boxBlur(a/500.0);
    case 9: return directional(a,b);
    case 10: return radial(u.p[0].xy,b);
    case 19: return u.p[0];
    case 23: case 24: return transformImage(op==24);
    case 25: {
      vec2 start = flipY(u.p[0].xy);
      vec2 end = flipY(u.p[1].xy);
      return sampleClipped(start+uv*(end-start));
    }
    case 26: case 32: return swirl(op==26);
    case 28: case 29: case 31: return lens(op);
    case 30: return ripple();
    case 33: return wave(a,b);
    case 34: return wrapImage();
    case 35: {
      vec2 d = vec2(1,-1)*(b/1000.0);
      vec4 relief = vec4(0.5,0.5,0.5,1.0)-texture(source,uv-d)*a+texture(source,uv+d)*a;
      return vec4(vec3((relief.r+relief.g+relief.b)/3.0),relief.a);
    }
    case 38: {
      float size = 1.0/max(a,1.0);
      vec2 pos = floor(surfaceUV()*a)*size+0.5*size;
      return texture(source,flipY(pos));
    }
    case 41: {
      vec2 pos = fract(surfaceUV()*vec2(b,a))+vec2(u.p[2].x,u.p[3].x);
      return texture(source,flipY(pos));
    }
  }
  vec4 c = texture(source,uv);
  switch (op) {
    case 11: return all(lessThan(abs(c.rgb-u.p[0].rgb),vec3(b))) ? vec4(0) : c;
    case 12: return vec4(c.a-c.rgb,c.a);
    // MaskToAlpha uses red as the output alpha even for a zero input alpha.
    case 13: return vec4(c.rgb/max(c.a,1e-8),c.r);
    case 14: return vec4(vec3(dot(c.rgb,vec3(0.2126,0.7152,0.0722))),c.a);
    case 15: case 16: return lightEffect(c,op==16);
    case 17: return c.a == 0.0 ? vec4(0) : vec4(((c.rgb/c.a-0.5)*max(b,0.0)+0.5+a)*c.a,c.a);
    case 18: return vec4(adjustHue(c.rgb,a),c.a);
    case 20: return u.p[0]*c.a;
    case 21: return vec4(mix(c.rgb,vec3(0.8,0.4,0.2)*((c.r+c.g+c.b)/3.0),a),c.a);
    case 22: {
      vec4 over = texture(target,uv);
      return c*(1.0-over.a)+over;
    }
    case 27: {
      float angle = uv.x*a;
      c.rgb += sin(angle)/cos(angle)*b*0.5;
      return c;
    }
    case 36: case 37: return sketch(c,a,op==36);
    case 39: {
      vec2 d = vec2(0.003,-0.003);
      c.rgb += texture(source,uv-d).rgb*a;
      c.rgb -= texture(source,uv+d).rgb*a;
      return c;
    }
    case 40: {
      float levels = max(1.0,floor(a));
      // Preserve the reciprocal and product before quantizing at a level edge.
      precise float invAlpha = 1.0/max(c.a,1e-8);
      precise vec3 straight = c.rgb*invAlpha;
      c.rgb = floor(straight*levels)/levels*c.a;
      return c;
    }
  }
  return c;
}

void main() {
  outputColor = applyFilter(int(u.params.x));
}
