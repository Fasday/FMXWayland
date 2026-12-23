#version 450
#extension GL_GOOGLE_include_directive : require
#include "filter_common.glsl"

// Input and Target are FMX surfaces. Second (cloud noise) and Back (page
// reverse) are bitmap textures, with their own sampling coordinates.
layout(set=0,binding=3) uniform sampler2D auxiliary;

vec4 fromAt(vec2 pos) { return texture(source,flipY(pos)); }
vec4 toAt(vec2 pos) { return texture(target,flipY(pos)); }
float radius(vec2 d) { return scaledRadius(d,1.0); }
vec2 direction(vec2 d) { return d/max(radius(d),1e-8); }
vec2 unitAt(float angle) { return vec2(cos(angle),sin(angle)); }
bool outside(vec2 pos) {
  return any(lessThan(pos,vec2(0))) || any(greaterThan(pos,vec2(1)));
}

vec4 blend(vec4 a, vec4 b, float t) {
  return a+t*(b-a);
}

vec4 boundary(vec2 q, float distanceToEdge, float fuzz) {
  float weight = fuzz>0.0 ? clamp((distanceToEdge+fuzz)/(2.0*fuzz),0.0,1.0)
                          : step(0.0,distanceToEdge);
  return blend(toAt(q),fromAt(q),weight);
}

vec2 cloudOffset(vec2 q, float seed) {
  q.y = fract(q.y+min(0.9,seed));
  return texture(auxiliary,q).rg*2.0-1.0;
}

vec4 bright(vec2 q, float t) {
  float lowest = 1.0;
  // Keep the first tap if every candidate exceeds the brightness threshold.
  vec4 darkest = fromAt(q-0.01*t);
  for (int y=0; y<4; ++y)
    for (int x=0; x<3; ++x) {
      vec4 tap = fromAt(q+(vec2(x,y)-1.0)*(0.01*t));
      float value = dot(tap.rgb,vec3(1,1.1,0.9));
      if (value<lowest) {
        lowest = value;
        darkest = tap;
      }
    }
  return blend(darkest,toAt(q),t);
}

vec4 magnify(vec2 q, vec2 center, float t) {
  vec2 delta = q-center;
  float r = radius(delta);
  float limit = t*0.7071068;
  if (r==0.0) return limit>0.0 ? toAt(q) : fromAt(q);
  vec2 dir = delta/r;
  float edge = max(abs(dir.x),abs(dir.y));
  if (r<limit) {
    edge *= 0.5;
    return toAt(center+(r/min(limit,edge))*((center+edge*dir)-center));
  }
  float fraction = radius(q-(center+limit*dir))/max(edge-limit,1e-8);
  return fromAt(center+fraction*((center+edge*dir)-center));
}

float cross2(vec2 a, vec2 b) { return a.x*b.y-b.x*a.y; }

bool inTriangle(vec2 pos, vec2 a, vec2 b, vec2 c) {
  float ab = cross2(a-pos,b-pos);
  float bc = cross2(b-pos,c-pos);
  float ca = cross2(c-pos,a-pos);
  return ab*bc>0.0 && bc*ca>0.0;
}

// TSwipeFilter calculates the fold geometry in bottom-up coordinates on Linux.
// Displace the strip between the two lines, then reflect the turned triangle
// in aspect-corrected space to sample the back of the page.
vec4 swipe(vec2 q) {
  vec2 a = u.p[0].xy, corner = u.p[1].xy, b = u.p[2].xy, c = u.p[3].xy;
  vec2 line = u.p[4].xy, parallelLine = u.p[5].xy;
  float aspect = u.p[6].x, depth = u.p[7].x;
  float f = line.x*q.x+line.y-q.y;
  float g = parallelLine.x*q.x+parallelLine.y-q.y;
  vec2 pos = q;
  if (f*g<=0.0 && depth>0.0 &&
      parallelLine.x!=0.0 && c.x!=corner.x) {
    float x = (q.y-parallelLine.y)/parallelLine.x;
    float h = radius(a-corner)/(c.x-corner.x)*(x-q.x);
    float k = h/depth;
    pos += k*k*k*k*depth*0.1*direction(corner-a);
    if (outside(pos)) return toAt(q);
  }
  if (inTriangle(pos,a,b,c) && aspect>0.0 && a!=corner) {
    vec2 scale = vec2(aspect,1.0);
    vec2 normal = normalize(a*scale-corner*scale);
    vec2 back = reflect(pos*scale,normal)-(reflect(corner*scale,normal)-a*scale);
    return texture(auxiliary,flipY(back/scale));
  }
  return inTriangle(pos,corner,b,c) ? toAt(q) : fromAt(pos);
}

vec4 transition(int op) {
  vec2 q = surfaceUV();
  float t = u.p[0].x/100.0;
  float seed = u.p[1].x;
  switch (op) {
    case 1: { // BandedSwirl
      vec2 center = flipY(u.p[3].xy);
      vec2 d = q-center;
      float r = radius(d);
      float angle = polarAngle(direction(d))+sin(r*u.p[2].x)*(u.p[1].x/100.0)*u.p[0].x;
      return blend(fromAt(fract(center+r*unitAt(angle))),toAt(q),t);
    }
    case 2: // Blind
      return fract(q.y*u.p[1].x)<t ? toAt(q) : fromAt(q);
    case 3: { // Blood
      vec2 pos = q;
      pos.y -= min(t+t*texture(auxiliary,vec2(q.x,seed)).r,1.0);
      return pos.y>0.0 ? fromAt(pos) : toAt(fract(pos));
    }
    case 4: { // Blur
      vec4 sum = vec4(0);
      vec2 delta = (q-0.5)*(t*0.02);
      for (int i=0; i<24; ++i) sum += fromAt(q-delta*float(i));
      return blend(sum/24.0,toAt(q),t);
    }
    case 5: return bright(q,t);
    case 6: { // Circle
      float fuzz = u.p[1].x;
      float r = -fuzz+t*(u.p[2].x+2.0*fuzz);
      return boundary(q,radius(q-flipY(u.p[3].xy))-r,fuzz);
    }
    case 7: { // Crumple
      vec2 pos = fract(q+cloudOffset(q/5.0,seed)*(1.0-abs(2.0*t-1.0)));
      return blend(fromAt(pos),toAt(pos),t);
    }
    case 8: // Dissolve
      return texture(auxiliary,fract(q+seed)).r>t ? fromAt(q) : toAt(q);
    case 9: { // Drop
      vec2 pos = q-vec2(0,texture(auxiliary,vec2(q.x/5.0,seed)).r*t);
      vec4 tap = sampleClipped(flipY(pos));
      return tap.a<=0.0 ? toAt(q) : blend(tap,toAt(q),t);
    }
    case 10: return blend(fromAt(q),toAt(q),t); // Fade
    case 11: { // Line
      vec2 origin = flipY(u.p[1].xy);
      origin += t*(flipY(u.p[3].xy)-origin);
      vec2 normal = direction(flipY(u.p[2].xy));
      return boundary(q,dot(normal,q-origin),u.p[4].x);
    }
    case 12: return magnify(q,flipY(u.p[1].xy),t);
    case 13: { // Pixelate
      float scale = abs(1.0-2.0*t);
      float count = 5.0+1000.0*scale*scale;
      vec2 pos = floor(q*count+0.5)/count;
      return blend(fromAt(pos),toAt(pos),clamp((t-0.4)/0.2,0.0,1.0));
    }
    case 14: { // Ripple
      vec2 dir = direction(q-0.5);
      float r = radius(q-0.5);
      float wave = cos(20.0*r-10.0*t);
      return blend(fromAt(0.5+dir*(r+t*wave*0.05)),
                   toAt(0.5+dir*(r+(1.0-t)*wave*0.05)),t);
    }
    case 15: { // RotateCrumple
      vec2 center = q+cloudOffset(q/10.0,seed)/10.0;
      vec2 d = q-center;
      float angle = polarAngle(direction(d))+6.2831841*t;
      vec2 pos = fract(center+unitAt(angle)*radius(d));
      return blend(fromAt(pos),toAt(pos),t);
    }
    case 16: { // Saturate
      vec4 color = clamp(fromAt(q)*(2.0*t+1.0),0.0,1.0);
      return t>0.8 ? blend(color,toAt(q),(t-0.8)*5.0) : color;
    }
    case 17: { // Shape
      vec2 d = q-0.5;
      float angle = (polarAngle(direction(d))+3.141592)/6.2831841;
      float offset = texture(auxiliary,vec2(angle,fract(seed+t/5.0))).r;
      return radius(d)<t*0.7071068+t*offset ? toAt(q) : fromAt(q);
    }
    case 18: { // Slide
      vec2 pos = q+flipY(u.p[1].xy)*t;
      return outside(pos) ? toAt(fract(pos)) : fromAt(pos);
    }
    case 19: return swipe(q);
    case 20: { // Swirl
      vec2 d = q-0.5;
      float r = radius(d);
      float angle = polarAngle(direction(d))+r*r*u.p[1].x*t;
      return blend(sampleClipped(flipY(0.5+unitAt(angle)*r)),toAt(q),t);
    }
    case 21: { // Water
      vec4 tap = fromAt(fract(q+cloudOffset(q/10.0,seed)*t));
      return tap.a<=0.0 ? toAt(q) : blend(tap,toAt(q),t);
    }
    case 22: { // Wave
      vec2 pos = q+vec2(0.1*t*sin(20.0*q.y+14.0*t),0);
      return blend(sampleClipped(flipY(pos)),toAt(q),t);
    }
    case 23: { // Wiggle
      vec2 dir = direction(q-0.5);
      float r = radius(q-0.5);
      float angle = (polarAngle(dir)+3.141592)/6.2831841;
      float offset = texture(auxiliary,vec2(angle,fract(t/3.0+r/5.0+seed))).r*2.0-1.0;
      vec2 a = 0.5+dir*(r+offset*2.0*min(0.3,t)*r);
      vec2 b = 0.5+dir*(r+offset*2.0*min(0.3,1.0-t)*r);
      return blend(fromAt(fract(a)),toAt(fract(b)),t);
    }
  }
  return fromAt(q);
}

void main() {
  outputColor = transition(int(u.params.x));
}
