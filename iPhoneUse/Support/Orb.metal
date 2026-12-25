// Mobile Dive • soft opal. A moving volume of pigment under a clear spherical cap.
// The shader only receives time, state and the smoothed microphone envelope.
#include <metal_stdlib>
using namespace metal;

namespace dive {
inline float sq(float a) { return a*a; }
inline float bell(float x) { return exp2(-1.442695f*sq(x)); }
inline float spot(float2 p, float w, float h) { return exp2(-1.442695f*(sq(p.x/w)+sq(p.y/h))); }
inline float2 rotate(float2 p, float angle) {
    float2 u = float2(cos(angle), sin(angle));
    return float2(dot(p,u), dot(p,float2(-u.y,u.x)));
}

constant float3 ink = float3(0.022,0.038,0.37);
constant float3 blue = float3(0.044,0.253,1.0);
constant float3 aqua = float3(0.11,0.995,0.947);
constant float3 lilac = float3(0.73,0.51,1.0);
constant float3 pearl = float3(0.92,0.995,1.0);

// Sample the front and back of the same drifting material along a refracted
// viewing ray. Broad density changes remain legible in the compact header.
inline float3 opal(float3 p, float t, float voice) {
    float3 bend = sin(2.55f*p.zxy+float3(t*0.71f,1.7f-t*0.9f,2.6f+t*0.46f));
    float3 q = p + (0.32f+0.115f*voice)*bend;
    q.xy = rotate(q.xy,0.49f*sin(3.1f*q.z+2.34f*p.y-0.62f*t));
    q.xy += 0.091f*sin(5.6f*q.yx+float2(0.47f*t,-0.57f*t));
    float mist = 0.18f*q.y - 0.17f*q.x + 0.56f*sin(3.9f*q.x+0.74f*t+0.6f)
                 + 0.32f*cos(4.4f*q.y - 1.6f*q.z + t*0.89f);
    float3 pigment = mix(ink,blue,smoothstep(-0.75f,0.62f,mist));
    float tide = q.x - 0.33f*q.z + 0.63f*sin(3.75f*q.y-t*0.68f);
    pigment = mix(pigment,lilac,0.91f*smoothstep(0.16f,1.10f,tide));
    pigment = mix(pigment,aqua,0.94f*smoothstep(-0.05f,0.94f,-tide+mist*0.52f));
    float milk = mist - 0.26f*sin(2.4f*q.z+t);
    return mix(pigment,pearl, 0.98f*smoothstep(0.13f,0.64f,milk));
}

float4 orb(float2 uv, float time, float level, float live, float flow, float aa, bool halo) {
    float amp = saturate(level)*saturate(live);
    float t = time*0.46f + flow*0.38f;
    float radius = 0.714f + 0.009f*sin(time*1.1f) + 0.026f*saturate(live) + amp*0.046f;
    float2 p = uv/radius;
    float r = length(p);
    float3 edge = mix(blue,lilac,smoothstep(-0.36f,0.9f,p.x+0.15f*sin(t)));
    edge = mix(edge,aqua,smoothstep(0.15f,0.94f,p.y-0.67f*p.x));
    float glow = (0.21f+0.12f*amp)*bell((r-1.f)/0.141f);
    glow *= halo ? 1.f-smoothstep(1.02f,1.235f,r) : 0.f;
    float4 ambient = float4(edge*glow,glow);
    if (r > 1.f+aa) return ambient;

    float z = sqrt(saturate(1.f-r*r));
    float2 q = rotate(p*(1.f-0.19f*z),0.54f*sin(t*0.63f)+0.67f*(1.f-z)-0.32f);
    float3 body = float3(0);
    for (int i=0; i<5; i++) {
        float depth = 0.265f*float(i)-0.46f;
        body += opal(float3(q,depth*z),t+depth*0.14f,amp)*0.20f;
    }
    float3 n = float3(p,z);
    float facing = saturate(dot(n,float3(-0.46,-0.65,0.60)));
    body = mix(body,pearl,(0.22f+0.15f*amp)*sq(facing));
    body *= 0.48f + 0.62f*z;
    body = mix(body,edge,0.81f*bell((z-0.33f)/0.19f));
    body = mix(body,ink, 0.31f*bell((z-0.51f)/0.11f));
    float2 key = rotate(p,-0.58f);
    float reflection = spot(float2(key.x,key.y+0.735f-0.6f*sq(key.x)),0.35f,0.050f);
    body = mix(body,pearl,0.66f*reflection);
    body += (0.23f+0.24f*amp)*aqua*spot(key-float2(0.08,0.72),0.65f,0.22f);
    // A broad pool of refracted sky opposite the soft key.
    float2 pool = float2(key.x, key.y-0.69f+0.48f*sq(key.x));
    body = mix(body, pearl, 0.39f*spot(pool,0.39f,0.096f));
    float rim = sq(1.f-z);
    body = mix(body,0.59f*edge+0.41f*pearl,rim);
    body += 0.31f*pearl*bell((z-0.136f)/0.068f)*(0.5f+sq(key.y));
    body = mix(body,float3(dot(body,float3(0.23,0.66,0.11))),saturate(-live)*0.65f);
    float cover = 1.f-smoothstep(1.f-aa,1.f+aa,r);
    return mix(ambient,float4(saturate(body),1),cover);
}
}
[[ stitchable ]] half4 diveOrb(float2 position, half4 source, float width, float time,
                               float level, float live, float flow, float scale) {
    float2 uv = 2.f*position/width-1.f;
    return half4(dive::orb(uv,time,level,live,flow,1.5f/(width*scale),true))*source.a;
}
