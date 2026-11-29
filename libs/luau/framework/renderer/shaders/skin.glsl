// Skinning (bones) shared by model.vert, highlight.vert and shadow.vert (included; #include is resolved by shader.luau).
//
// The palette is a dynamic uniform entry per skinned pose (renderer/skin.luau): one 3x4 matrix per bone, three vec4 rows each, bone b in rows 3b .. 3b+2. A bone's matrix takes
// a point (or direction) of the mesh as the file has it (bind pose) to where the pose puts it. At most 128 bones (SKIN_MAX_BONES in configs/renderer.luau).
// The vertex carries 4 bone numbers and 4 weights (0..1, normalized again here, so any scale works). All weights zero = the vertex is not skinned.
// The set number can be changed before the include: shadow.vert has only this one set (#define SKIN_SET 0).
#ifndef SKIN_SET
#define SKIN_SET 7
#endif
layout(set = SKIN_SET, binding = 0) uniform SkinPalette {
    vec4 rows[384];
} skinPalette;

void skinVertex(vec3 pos, vec3 normal, uvec4 bones, vec4 weights, out vec3 outPos, out vec3 outNormal) {
    float total = weights.x + weights.y + weights.z + weights.w;
    if (total < 0.0001) {
        outPos = pos;
        outNormal = normal;
        return;
    }
    vec4 p = vec4(pos, 1.0);
    vec3 sp = vec3(0.0);
    vec3 sn = vec3(0.0);
    for (int i = 0; i < 4; i++) {
        float w = weights[i] / total;
        if (w <= 0.0) {
            continue;
        }
        uint b = min(bones[i], 127u) * 3u;
        vec4 r0 = skinPalette.rows[b];
        vec4 r1 = skinPalette.rows[b + 1u];
        vec4 r2 = skinPalette.rows[b + 2u];
        sp += w * vec3(dot(r0, p), dot(r1, p), dot(r2, p));
        sn += w * vec3(dot(r0.xyz, normal), dot(r1.xyz, normal), dot(r2.xyz, normal));
    }
    outPos = sp;
    float l = length(sn);
    outNormal = l > 1e-6 ? sn / l : normal;
}
