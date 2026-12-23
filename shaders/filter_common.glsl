// TVulkanUniforms retains the viewport prefix. Parameter order is defined
// per operation in FireLinux.Vulkan.Filters.
layout(std140,set=0,binding=0) uniform Uniforms {
  mat4 mvp, model, normalMatrix;
  vec4 color, diffuse, specular, ambient, emission, options, eye, opacityMod, params;
  vec4 lights[32];
  vec4 p[16];
} u;
layout(set=0,binding=1) uniform sampler2D source;
layout(set=0,binding=2) uniform sampler2D target;
layout(location=0) in vec3 worldPos;
layout(location=1) in vec3 worldNormal;
layout(location=2) in vec4 vertexColor;
layout(location=3) in vec2 uv;
layout(location=0) out vec4 outputColor;

// Point uniforms and render targets use top-down coordinates on Vulkan.
// Some of the FMX formulas work in bottom-up texture coordinates instead.
vec2 flipY(vec2 pos) {
  return vec2(pos.x,1.0-pos.y);
}

// For one-to-one filters match the bottom-up interpolation of the FMX GL
// quad. Flipping an already interpolated Y can select the opposite side of
// an exact floor/fract boundary, shifting a whole row of tiles.
vec2 surfaceUV() {
  vec2 size = vec2(textureSize(source,0));
  float dy = size.x*(1.0/(size.x*size.y));
  float height = u.params.w;
  // FMX splits the quad on its top-right / bottom-left diagonal. Interpolate
  // from the first vertex of each triangle, relative to pixel centres.
  precise float top = 1.0-(height-0.5)*dy;
  precise float bottom = -(height-0.5-size.y)*dy;
  float base = uv.x+uv.y < 1.0 ? top : bottom;
  float row = floor(height-gl_FragCoord.y);
  // Keep the low bits across cancellation even on devices without fused FMA.
  float coarse = uintBitsToFloat(floatBitsToUint(dy)&0xffffc000u);
  precise float y = (base+row*coarse)+row*(dy-coarse);
  return vec2(uv.x,y);
}

vec4 sampleClipped(vec2 pos) {
  bool inside = all(greaterThanEqual(pos,vec2(0))) && all(lessThanEqual(pos,vec2(1)));
  return inside ? texture(source,pos) : vec4(0);
}

float scaledRadius(vec2 delta, float aspect) {
  delta.y /= max(aspect,1e-8);
  float r2 = dot(delta,delta);
  return r2 == 0.0 ? 0.0 : 1.0/inversesqrt(r2);
}

// Use the same angular approximation as the FMX swirl filters. Angle errors
// become visible on the outer bands when strength and radius are large.
float polarAngle(vec2 v) {
  vec2 a = abs(v);
  float major = max(a.x,a.y);
  if (major == 0.0) return 0.0;
  float t = min(a.x,a.y)*(1.0/major);
  float x = t*t;
  float p = 0.0574773103-0.0134804696*x;
  p = p*x-0.121239103;
  p = p*x+0.1956359;
  p = p*x-0.33299461;
  float angle = t*(p*x+0.999995589);
  if (a.y > a.x) angle = 1.57079601-angle;
  if (v.x < 0.0) angle = 3.14159298-angle;
  return v.y < 0.0 ? -angle : angle;
}
