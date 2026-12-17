#version 450
#extension GL_GOOGLE_include_directive : require
#include "filter_common.glsl"

// TCanvasHelper supplies premultiplied vertex colors and TCanvasGradientMaterial
// premultiplies the stops. The blend state uses ONE, ONE_MINUS_SRC_ALPHA.
vec4 gradient(float pos, int count) {
  float left = u.p[3].x;
  vec4 color = u.p[4];
  if (pos < left) return color;
  for (int i=1; i<count; ++i) {
    float right = u.p[3+2*i].x;
    vec4 next = u.p[4+2*i];
    // Equal offsets create a hard edge. At the edge the later stop wins.
    if (pos < right && right > left)
      return color+((pos-left)/(right-left))*(next-color);
    left = right;
    color = next;
  }
  return color;
}

// Integral of a pixel square clipped by a line at signed distance d.
// The two projections give a trapezoidal distribution of distances.
float halfPlane(float d, vec2 normal) {
  vec2 n = abs(normal);
  float a = max(n.x,n.y);
  float b = min(n.x,n.y);
  float t = abs(d);
  float tail = max(0.5*(a+b)-t,0.0);
  float area = t <= 0.5*(a-b) ? 0.5-t/a : tail*tail/max(2.0*a*b,1e-8);
  return d < 0.0 ? 1.0-area : area;
}

float roundedCoverage(vec2 pos, vec2 extent, float radius, vec2 axis) {
  vec2 q = pos-extent;
  if (max(q.x,q.y) >= 0.71) return 0.0;
  vec2 v = q+radius;
  if (min(v.x,v.y) <= 0.0 || radius <= 0.0) {
    if (max(q.x,q.y) <= -0.71) return 1.0;
    // Account for the opposite side too when both edges cross a pixel.
    if (axis.y == 0.0) {
      vec2 span = min(clamp(0.5-q,0.0,1.0),2.0*extent);
      return span.x*span.y;
    }
    float area = halfPlane(max(q.x,q.y),axis);
    if (min(extent.x,extent.y) < 0.71)
      area = max(0.0,area-halfPlane(min(pos.x+extent.x,pos.y+extent.y),axis));
    return area;
  }
  float len = length(v);
  // Inside the corner quadrant the arc, not the box, bounds the fill.
  float arcDistance = len-radius;
  if (arcDistance >= 0.71) return 0.0;
  if (arcDistance <= -0.71) return 1.0;
  vec2 n = v/len;
  vec2 normal = vec2(n.x*axis.x-n.y*axis.y,n.y*axis.x+n.x*axis.y);
  // Mean sagitta of the arc across a pixel.
  return halfPlane(arcDistance+0.04166667/max(radius,0.5),normal);
}

float canvasCoverage() {
  vec4 box = u.p[11]; // centre and half extents, in framebuffer pixels
  vec4 radii = u.p[12]; // TL, TR, BL, BR
  vec2 axis = u.p[13].xy;
  float width = u.p[13].z;
  vec2 p = gl_FragCoord.xy-box.xy;
  vec2 local = vec2(dot(p,axis),dot(p,vec2(-axis.y,axis.x)));
  vec2 pos = abs(local);
  vec2 pair = local.y < 0.0 ? radii.xy : radii.zw;
  float r = local.x < 0.0 ? pair.x : pair.y;
  if ((local.x < 0.0) != (local.y < 0.0)) axis.y = -axis.y;
  float outer = roundedCoverage(pos,box.zw+width,r > 0.0 ? r+width : 0.0,axis);
  if (width <= 0.0 || min(box.z,box.w) <= width) return outer;
  return max(0.0,outer-roundedCoverage(pos,box.zw-width,max(0.0,r-width),axis));
}

void main() {
  int op = int(u.params.x);
  if (op == 0) {
    outputColor = vertexColor;
  } else if (op == 1) {
    outputColor = texture(source,uv)*vertexColor;
  } else if (op <= 4) {
    vec2 start = u.p[0].xy;
    vec2 axis = u.p[1].xy-start;
    float length2 = dot(axis,axis);
    float pos = 0.0;
    if (length2 > 0.0) {
      float inv = inversesqrt(length2);
      pos = dot(inv*axis,uv-start)/(1.0/inv);
    }
    outputColor = gradient(pos,op);
  } else {
    vec2 delta = uv-u.p[2].xy;
    outputColor = gradient(1.0-2.0*scaledRadius(delta,1.0),op-3);
  }
  if (u.params.z != 0.0)
    outputColor *= canvasCoverage();
}
