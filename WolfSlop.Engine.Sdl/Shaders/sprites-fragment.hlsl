// Native SDL GPU shaders. Uniforms and resources follow SDL's register-space conventions.
struct Camera { float2 position; float2 direction; float2 plane; float2 screenSize; float4 look; float4 columns; };
struct MapInfo { uint width; uint height; uint spriteCount; uint padding; };
struct RenderCell { uint materialIndex; uint floorLayer; uint ceilingLayer; uint flags; };
struct RayHit { float distance; float wallU; uint hitCell; uint side; };
struct WallMaterial { uint north; uint east; uint south; uint west; };
struct UpperCell { float bottomZ; float topZ; uint materialIndex; float verticalTileScale; };
struct Sprite { float2 position; uint textureLayer; uint ownerCell; float2 scale; float elevation; uint kind; };
struct LightEnvironment {
    float4 ambientOutdoor;
    float4 ambientIndoor;
    float4 sunDirection;
    float4 sunColor;
    float4 skyTint;
    uint4 countsAndFlags;
};
struct GpuLight {
    float4 positionRange;
    float4 colorFalloff;
    float4 directionParam;
    float4 rightParam;
    uint4 meta;
};
float choose(float a,float b,bool c) { return c?b:a; }
uint choose(uint a,uint b,bool c) { return c?b:a; }
float2 choose(float2 a,float2 b,bool c) { return c?b:a; }
float3 choose(float3 a,float3 b,bool c) { return c?b:a; }
struct VertexOutput {
    float4 position : SV_Position;
    float2 uv : TEXCOORD0;
    float depth : TEXCOORD1;
    nointerpolation uint textureLayer : TEXCOORD2;
    nointerpolation uint ownerCell : TEXCOORD3;
    nointerpolation uint kind : TEXCOORD4;
    float3 worldPos : TEXCOORD5;
    float3 worldNormal : TEXCOORD6;
};
cbuffer CameraBuffer:register(b0,space3) { Camera camera; };
cbuffer MapBuffer:register(b1,space3) { MapInfo mapInfo; };
cbuffer SkyBuffer:register(b2,space3) { float4 skySettings; float4 sceneShading; };
cbuffer LightEnvBuffer:register(b3,space3) { LightEnvironment lightEnv; };
Texture2DArray<float4> spriteTextures:register(t0,space2);
SamplerState spriteSampler:register(s0,space2);
StructuredBuffer<RayHit> rayHits:register(t1,space2);
StructuredBuffer<RenderCell> worldMap:register(t2,space2);
StructuredBuffer<GpuLight> lights:register(t3,space2);
StructuredBuffer<UpperCell> upperMap:register(t4,space2);

bool isPointSkyOpen(float3 worldPos) {
    if (any(worldPos.xy < float2(0.0, 0.0)) ||
        worldPos.x >= float(mapInfo.width) || worldPos.y >= float(mapInfo.height)) {
        return true;
    }
    uint index = uint(worldPos.y) * mapInfo.width + uint(worldPos.x);
    if (worldPos.z < 0.995 && (worldMap[index].flags & 4u) == 0u) {
        return false;
    }
    if (skySettings.z > 1.0) {
        UpperCell upper = upperMap[index];
        if (upper.topZ > upper.bottomZ && upper.topZ > worldPos.z + 0.005) {
            return false;
        }
    }
    return true;
}

bool isCellSkyOpen(float2 worldXY) {
    return isPointSkyOpen(float3(worldXY, 0.5));
}

float traceLocalShadow(float3 origin, float3 lightPos, float3 normal) {
    float3 start = origin + normal * 0.035;
    float2 deltaXY = lightPos.xy - start.xy;
    float dist2D = length(deltaXY);

    float dz = lightPos.z - start.z;
    if ((start.z < 0.995 && lightPos.z > 1.005) || (start.z > 1.005 && lightPos.z < 0.995)) {
        float tRoof = (1.0 - start.z) / dz;
        float2 roofXY = start.xy + deltaXY * tRoof;
        if (!isCellSkyOpen(roofXY)) {
            return 0.0;
        }
    }

    if (dist2D < 0.02) {
        return 1.0;
    }

    float2 dir = deltaXY / dist2D;
    int mapX = int(floor(start.x));
    int mapY = int(floor(start.y));
    int endX = int(floor(lightPos.x));
    int endY = int(floor(lightPos.y));

    if (mapX == endX && mapY == endY) {
        return 1.0;
    }

    float deltaDistX = abs(dir.x) > 1e-6 ? abs(1.0 / dir.x) : 1e30;
    float deltaDistY = abs(dir.y) > 1e-6 ? abs(1.0 / dir.y) : 1e30;
    int stepX = dir.x < 0.0 ? -1 : 1;
    int stepY = dir.y < 0.0 ? -1 : 1;
    float sideDistX = (dir.x < 0.0 ? (start.x - float(mapX)) : (float(mapX) + 1.0 - start.x)) * deltaDistX;
    float sideDistY = (dir.y < 0.0 ? (start.y - float(mapY)) : (float(mapY) + 1.0 - start.y)) * deltaDistY;

    [loop]
    for (uint i = 0u; i < 32u; i++) {
        float hitDist;
        if (sideDistX < sideDistY) {
            hitDist = sideDistX;
            sideDistX += deltaDistX;
            mapX += stepX;
        } else {
            hitDist = sideDistY;
            sideDistY += deltaDistY;
            mapY += stepY;
        }

        if (hitDist >= dist2D - 0.02) {
            return 1.0;
        }

        if (mapX < 0 || mapY < 0 || mapX >= int(mapInfo.width) || mapY >= int(mapInfo.height)) {
            return 1.0;
        }

        float nextDist = min(min(sideDistX, sideDistY), dist2D);
        float zEntry = start.z + dz * saturate(hitDist / dist2D);
        float zExit = start.z + dz * saturate(nextDist / dist2D);
        uint index = uint(mapY) * mapInfo.width + uint(mapX);

        if (skySettings.z > 1.0 && max(zEntry, zExit) > 1.0) {
            UpperCell upper = upperMap[index];
            if (upper.topZ > upper.bottomZ && max(zEntry, zExit) > upper.bottomZ && min(zEntry, zExit) < upper.topZ) {
                if (mapX != endX || mapY != endY) {
                    return 0.0;
                }
            }
        }

        if (min(zEntry, zExit) >= 1.0) {
            if (dz >= 0.0 && skySettings.z <= 1.0) { return 1.0; }
            continue;
        }

        RenderCell cell = worldMap[index];
        if ((cell.flags & 8u) != 0u) {
            if ((cell.flags & 1u) != 0u) {
                bool normalX = (cell.flags & 16u) != 0u;
                float nComp = normalX ? dir.x : dir.y;
                if (abs(nComp) > 1e-6) {
                    float plane = (normalX ? float(mapX) : float(mapY)) + 0.5;
                    float orig = normalX ? start.x : start.y;
                    float t = (plane - orig) / nComp;
                    if (t > 0.0 && t < dist2D - 0.02 && t <= min(sideDistX, sideDistY) + 1e-4) {
                        float zDoor = start.z + dz * (t / dist2D);
                        float along = normalX
                            ? (start.y + t * dir.y - float(mapY))
                            : (start.x + t * dir.x - float(mapX));
                        float opened = float(cell.flags >> 16u) / 65535.0;
                        if (zDoor <= 1.0 && along >= opened && along < 1.0) {
                            return 0.0;
                        }
                    }
                }
            }
            continue;
        }

        if ((cell.flags & 1u) != 0u) {
            if (mapX == endX && mapY == endY) {
                return 1.0;
            }
            return 0.0;
        }
    }
    return 1.0;
}

float traceDirectionalShadow(float3 origin, float3 toSun, float3 normal, bool isOutdoor) {
    bool skyOnly = (lightEnv.countsAndFlags.y & 2u) != 0u;
    bool castShadows = (lightEnv.countsAndFlags.y & 1u) != 0u;

    if (!castShadows) {
        return (!skyOnly || isOutdoor) ? 1.0 : 0.0;
    }

    if (toSun.z <= 0.005) {
        return 0.0;
    }

    float3 start = origin + normal * 0.035;
    if (skyOnly && !isPointSkyOpen(start)) {
        return 0.0;
    }

    float maxHeight = max(1.0, skySettings.z);
    if (start.z >= maxHeight - 0.005) {
        return (!skyOnly || isOutdoor) ? 1.0 : 0.0;
    }

    float rise = max(maxHeight - start.z, 0.0);
    float horizLen = length(toSun.xy);
    float maxDist2D = rise * horizLen / toSun.z;

    if (skyOnly && start.z < 0.995) {
        float roofDist2D = (1.0 - start.z) * horizLen / toSun.z;
        float2 roofXY = start.xy + (horizLen > 1e-6 ? (toSun.xy / horizLen) * roofDist2D : float2(0.0, 0.0));
        if (!isPointSkyOpen(float3(roofXY, 0.5))) {
            return 0.0;
        }
    }

    if (maxDist2D < 0.02 || horizLen < 1e-6) {
        return 1.0;
    }

    float2 dir = toSun.xy / horizLen;
    float slopeZ = toSun.z / horizLen;
    int mapX = int(floor(start.x));
    int mapY = int(floor(start.y));
    float deltaDistX = abs(dir.x) > 1e-6 ? abs(1.0 / dir.x) : 1e30;
    float deltaDistY = abs(dir.y) > 1e-6 ? abs(1.0 / dir.y) : 1e30;
    int stepX = dir.x < 0.0 ? -1 : 1;
    int stepY = dir.y < 0.0 ? -1 : 1;
    float sideDistX = (dir.x < 0.0 ? (start.x - float(mapX)) : (float(mapX) + 1.0 - start.x)) * deltaDistX;
    float sideDistY = (dir.y < 0.0 ? (start.y - float(mapY)) : (float(mapY) + 1.0 - start.y)) * deltaDistY;

    [loop]
    for (uint i = 0u; i < 24u; i++) {
        float hitDist;
        if (sideDistX < sideDistY) {
            hitDist = sideDistX;
            sideDistX += deltaDistX;
            mapX += stepX;
        } else {
            hitDist = sideDistY;
            sideDistY += deltaDistY;
            mapY += stepY;
        }

        if (hitDist >= maxDist2D) {
            return 1.0;
        }

        if (mapX < 0 || mapY < 0 || mapX >= int(mapInfo.width) || mapY >= int(mapInfo.height)) {
            return 1.0;
        }

        float nextDist = min(min(sideDistX, sideDistY), maxDist2D);
        float zEntry = start.z + hitDist * slopeZ;
        float zExit = start.z + nextDist * slopeZ;
        uint index = uint(mapY) * mapInfo.width + uint(mapX);

        if (skySettings.z > 1.0 && zExit > 1.0) {
            UpperCell upper = upperMap[index];
            if (upper.topZ > upper.bottomZ && zExit > upper.bottomZ && zEntry < upper.topZ) {
                return 0.0;
            }
        }

        if (zEntry >= 1.0) {
            continue;
        }

        RenderCell cell = worldMap[index];
        if ((cell.flags & 8u) != 0u) {
            if ((cell.flags & 1u) != 0u) {
                bool normalX = (cell.flags & 16u) != 0u;
                float nComp = normalX ? dir.x : dir.y;
                if (abs(nComp) > 1e-6) {
                    float plane = (normalX ? float(mapX) : float(mapY)) + 0.5;
                    float orig = normalX ? start.x : start.y;
                    float t = (plane - orig) / nComp;
                    if (t > 0.0 && t < maxDist2D && t <= min(sideDistX, sideDistY) + 1e-4) {
                        float along = normalX
                            ? (start.y + t * dir.y - float(mapY))
                            : (start.x + t * dir.x - float(mapX));
                        float opened = float(cell.flags >> 16u) / 65535.0;
                        if (along >= opened && along < 1.0) {
                            return 0.0;
                        }
                    }
                }
            }
            continue;
        }

        if ((cell.flags & 1u) != 0u) {
            return 0.0;
        }
    }
    return 1.0;
}

float3 applySpriteLighting(float3 albedo, float3 worldPos, float3 normal, bool isOutdoor, float specMask, float emissive) {
    bool legacyMode = (lightEnv.countsAndFlags.y & 4u) != 0u;
    uint lightCount = lightEnv.countsAndFlags.x;
    if (legacyMode && lightEnv.sunDirection.w <= 0.0 && lightCount == 0u) {
        return albedo * (isOutdoor ? lightEnv.ambientOutdoor.rgb : lightEnv.ambientIndoor.rgb);
    }

    float3 cameraPos = float3(camera.position.x, camera.position.y, 0.5 + camera.look.y);
    float3 viewVec = cameraPos - worldPos;
    float viewLen = length(viewVec);
    float3 V = viewLen > 1e-5 ? (viewVec / viewLen) : float3(0.0, 0.0, 1.0);

    float3 baseAmbient = isOutdoor ? lightEnv.ambientOutdoor.rgb : lightEnv.ambientIndoor.rgb;
    float hemi = legacyMode ? 1.0 : (0.86 + 0.14 * normal.z);
    float3 diffuseSum = baseAmbient * hemi;
    float3 specularSum = float3(0.0, 0.0, 0.0);

    float specIntensity = lightEnv.ambientOutdoor.w * specMask;
    float specPower = max(lightEnv.ambientIndoor.w, 1.0);

    if (lightEnv.sunDirection.w > 0.0) {
        float3 L = lightEnv.sunDirection.xyz;
        // Soft wrap diffuse on 2D sprite cutouts so curved bodies (cars/pillars) read smoothly.
        float ndotl = saturate((dot(normal, L) + 0.25) / 1.25);
        if (ndotl > 0.0) {
            float shadow = traceDirectionalShadow(worldPos, L, normal, isOutdoor);
            if (shadow > 0.0) {
                float3 sunRadiant = lightEnv.sunColor.rgb * (lightEnv.sunDirection.w * shadow);
                diffuseSum += sunRadiant * ndotl;
                if (specIntensity > 0.0) {
                    float3 H = normalize(L + V);
                    float spec = pow(max(dot(normal, H), 0.0), specPower) * specIntensity;
                    specularSum += sunRadiant * spec;
                }
            }
        }
    }

    [loop]
    for (uint li = 0u; li < lightCount; li++) {
        GpuLight light = lights[li];
        uint kind = light.meta.x;
        uint flags = light.meta.y;
        float range = light.positionRange.w;
        float softRadius = max(light.colorFalloff.w, 0.15);

        if (kind == 2u) {
            float3 center = light.positionRange.xyz;
            float3 areaNormal = light.directionParam.xyz;
            float3 areaRight = light.rightParam.xyz;
            float halfW = light.directionParam.w;
            float halfH = light.rightParam.w;
            float maxReach = range + sqrt(halfW * halfW + halfH * halfH);
            float3 toSurface = worldPos - center;
            if (dot(toSurface, toSurface) >= maxReach * maxReach) { continue; }
            float planeDist = dot(toSurface, areaNormal);
            bool twoSided = (flags & 2u) != 0u;
            if (!twoSided && planeDist <= 0.0) { continue; }
            float3 areaUp = normalize(cross(areaNormal, areaRight));
            float localX = clamp(dot(toSurface, areaRight), -halfW, halfW);
            float localY = clamp(dot(toSurface, areaUp), -halfH, halfH);
            float3 closestPoint = center + areaRight * localX + areaUp * localY;
            float3 delta = closestPoint - worldPos;
            float distSq = dot(delta, delta);
            if (distSq >= range * range) { continue; }
            float dist = sqrt(max(distSq, 1e-6));
            float3 L = delta / dist;
            float ndotl = saturate((dot(normal, L) + 0.25) / 1.25);
            if (ndotl <= 0.0) { continue; }
            float emitterCos = twoSided ? abs(dot(areaNormal, -L)) : max(dot(areaNormal, -L), 0.0);
            float ratio = dist / range;
            float window = saturate(1.0 - ratio * ratio);
            window *= window;
            float atten = lerp(0.35, 1.0, emitterCos) * window / (1.0 + distSq / (softRadius * softRadius));
            if (atten <= 0.001) { continue; }
            float shadow = (flags & 1u) != 0u ? traceLocalShadow(worldPos, closestPoint, normal) : 1.0;
            if (shadow <= 0.0) { continue; }
            float3 radiant = light.colorFalloff.rgb * (atten * shadow);
            diffuseSum += radiant * ndotl;
            if (specIntensity > 0.0) {
                float3 H = normalize(L + V);
                float spec = pow(max(dot(normal, H), 0.0), specPower) * specIntensity;
                specularSum += radiant * spec;
            }
        } else {
            float3 delta = light.positionRange.xyz - worldPos;
            float distSq = dot(delta, delta);
            if (distSq >= range * range) { continue; }
            float dist = sqrt(max(distSq, 1e-6));
            float3 L = delta / dist;
            float ndotl = saturate((dot(normal, L) + 0.25) / 1.25);
            if (ndotl <= 0.0) { continue; }
            float cone = 1.0;
            if (kind == 1u) {
                float cosTheta = dot(-L, light.directionParam.xyz);
                float cosOuter = light.directionParam.w;
                if (cosTheta <= cosOuter) { continue; }
                float cosInner = max(light.rightParam.w, cosOuter + 0.0001);
                cone = smoothstep(cosOuter, cosInner, cosTheta);
            }
            float ratio = dist / range;
            float window = saturate(1.0 - ratio * ratio);
            window *= window;
            float atten = cone * window / (1.0 + distSq / (softRadius * softRadius));
            if (atten <= 0.001) { continue; }
            float shadow = (flags & 1u) != 0u ? traceLocalShadow(worldPos, light.positionRange.xyz, normal) : 1.0;
            if (shadow <= 0.0) { continue; }
            float3 radiant = light.colorFalloff.rgb * (atten * shadow);
            diffuseSum += radiant * ndotl;
            if (specIntensity > 0.0) {
                float3 H = normalize(L + V);
                float spec = pow(max(dot(normal, H), 0.0), specPower) * specIntensity;
                specularSum += radiant * spec;
            }
        }
    }

    float3 lit = albedo * diffuseSum + specularSum;
    if (emissive > 0.0) {
        lit = max(lit, albedo * emissive);
    }
    float3 over = max(lit - 0.85, 0.0);
    return min(lit, 0.85) + 0.15 * tanh(over / 0.15);
}

bool isOccludedByUpper(float2 rayDir, float focalLength, float horizonOffset, float cameraHeight, float ceilingDepth, float maxDistance) {
    float maxUpper = skySettings.z;
    if (maxUpper <= 1.0 || horizonOffset >= -0.0001) {
        return false;
    }

    float slopeZ = -horizonOffset / focalLength;
    float maxUpperDist = (maxUpper - cameraHeight) / slopeZ;
    float limit = min(maxDistance, maxUpperDist);
    if (limit <= ceilingDepth) {
        return false;
    }

    float2 startXY = camera.position + rayDir * ceilingDepth;
    int mapX = int(floor(startXY.x));
    int mapY = int(floor(startXY.y));

    float deltaDistX = abs(rayDir.x) > 1e-6 ? abs(1.0 / rayDir.x) : 1e30;
    float deltaDistY = abs(rayDir.y) > 1e-6 ? abs(1.0 / rayDir.y) : 1e30;
    int stepX = rayDir.x < 0.0 ? -1 : 1;
    int stepY = rayDir.y < 0.0 ? -1 : 1;
    float sideDistX = ceilingDepth + (rayDir.x < 0.0 ? (startXY.x - float(mapX)) : (float(mapX) + 1.0 - startXY.x)) * deltaDistX;
    float sideDistY = ceilingDepth + (rayDir.y < 0.0 ? (startXY.y - float(mapY)) : (float(mapY) + 1.0 - startXY.y)) * deltaDistY;

    if (mapX >= 0 && mapY >= 0 && mapX < int(mapInfo.width) && mapY < int(mapInfo.height)) {
        uint idx = uint(mapY) * mapInfo.width + uint(mapX);
        UpperCell upper = upperMap[idx];
        if (upper.topZ > upper.bottomZ && upper.topZ > 1.0) {
            if (upper.bottomZ <= 1.0001) {
                return true;
            }
            float dExit = min(min(sideDistX, sideDistY), limit);
            float zExit = cameraHeight + dExit * slopeZ;
            if (zExit >= upper.bottomZ) {
                float dSoffit = (upper.bottomZ - cameraHeight) / slopeZ;
                if (dSoffit <= limit) {
                    return true;
                }
            }
        }
    }

    [loop]
    for (uint i = 0u; i < 128u; i++) {
        float dEntry;
        if (sideDistX < sideDistY) {
            dEntry = sideDistX;
            sideDistX += deltaDistX;
            mapX += stepX;
        } else {
            dEntry = sideDistY;
            sideDistY += deltaDistY;
            mapY += stepY;
        }

        if (dEntry >= limit) {
            break;
        }

        if (mapX < 0 || mapY < 0 || mapX >= int(mapInfo.width) || mapY >= int(mapInfo.height)) {
            if ((mapX < 0 && stepX < 0) || (mapX >= int(mapInfo.width) && stepX > 0) ||
                (mapY < 0 && stepY < 0) || (mapY >= int(mapInfo.height) && stepY > 0)) {
                break;
            }
            continue;
        }

        uint idx = uint(mapY) * mapInfo.width + uint(mapX);
        UpperCell upper = upperMap[idx];
        if (upper.topZ <= upper.bottomZ || upper.topZ <= 1.0) {
            continue;
        }

        float zEntry = cameraHeight + dEntry * slopeZ;
        if (zEntry >= upper.bottomZ && zEntry < upper.topZ) {
            return true;
        }

        if (zEntry < upper.bottomZ) {
            float dExit = min(min(sideDistX, sideDistY), limit);
            float zExit = cameraHeight + dExit * slopeZ;
            if (zExit >= upper.bottomZ) {
                float dSoffit = (upper.bottomZ - cameraHeight) / slopeZ;
                if (dSoffit <= limit) {
                    return true;
                }
            }
        }
    }
    return false;
}

float4 fragmentMain(VertexOutput input) : SV_Target0 {
    // Evaluate derivatives before the per-column occlusion branch/discard.
    float2 gradientX = ddx(input.uv);
    float2 gradientY = ddy(input.uv);
    float2 position = input.position.xy;
    if (uint(position.x) % uint(camera.columns.x) != uint(camera.columns.y)) discard;
    if (position.x >= camera.screenSize.x) { discard; }
    float2 ray = camera.direction + camera.plane * (2.0 * position.x / camera.screenSize.x - 1.0);
    float worldDistance = input.depth * length(ray);
    if (camera.look.z > 0.0 && worldDistance >= camera.look.z) { discard; }
    float focalLength = camera.screenSize.x / (2.0 * length(camera.plane));
    float horizon = camera.screenSize.y * 0.5 + tan(camera.look.x) * focalLength;
    float offset = input.position.y - horizon;
    RayHit hit = rayHits[uint(position.x)];
    // Ray depth only occludes the projected wall, not the sky above its roof.
    // Match the wall pass's bounds, including pitch and camera elevation.
    if (hit.hitCell != 0u && hit.hitCell != input.ownerCell && input.depth >= hit.distance) {
        // Non-wall ray blockers retain their existing occlusion behavior.
        if ((worldMap[hit.hitCell - 1u].flags & 2u) == 0u) { discard; }
        float lineHeight = focalLength / hit.distance;
        float wallCenter = horizon + camera.look.y * lineHeight;
        if (input.position.y >= wallCenter - lineHeight * 0.5 &&
            input.position.y < wallCenter + lineHeight * 0.5) {
            discard;
        }
        // Below the wall, the ground still hides the sprite.
        if (offset >= -0.0001) { discard; }
    }
    // Above the horizon, solid ceilings and upper architecture (bridges, buildings,
    // mountains) occlude any sprite pixel behind them, even without a ground wall hit.
    float cameraHeight = 0.5 + camera.look.y;
    float ceilingGap = 1.0 - cameraHeight;
    if (ceilingGap > 0.0001 && offset < -0.0001) {
        float ceilingDepth = focalLength * ceilingGap / -offset;
        if (ceilingDepth > 0.0 && ceilingDepth < input.depth - 0.0001) {
            float2 ceilingPosition = camera.position + ray * ceilingDepth;
            if (all(ceilingPosition >= float2(0.0, 0.0)) &&
                ceilingPosition.x < float(mapInfo.width) && ceilingPosition.y < float(mapInfo.height)) {
                uint2 tile = uint2(ceilingPosition);
                if ((worldMap[tile.y * mapInfo.width + tile.x].flags & 4u) == 0u) { discard; }
            }
            if (skySettings.z > 1.0 &&
                isOccludedByUpper(ray, focalLength, offset, cameraHeight, ceilingDepth, input.depth - 0.0001)) {
                discard;
            }
        }
    }

    // Mips store premultiplied RGBA; blending uses ONE, ONE_MINUS_SRC_ALPHA.
    float4 color = spriteTextures.SampleGrad(spriteSampler,float3(input.uv,input.textureLayer),gradientX,gradientY);
    if ((input.kind & 32u) != 0u) { color = color.bgra; }
    if ((input.kind & 64u) != 0u) { color = color.grba; }
    float fog = 0.0;
    float visibility = 1.0;
    if (camera.look.z > 0.0) {
        fog = smoothstep(camera.look.w, camera.look.z, worldDistance);
        // Tall silhouettes also dissolve into sky away from the hazy horizon.
        visibility = 1.0 - smoothstep(camera.look.z * 0.9, camera.look.z, worldDistance);
    }
    bool isOpaque = (input.kind & 4u) != 0u;
    if (!isOpaque && color.a == 0.0) {
        discard;
    }
    float emissive = float((input.kind >> 8u) & 15u) / 15.0;
    bool isOutdoor = isPointSkyOpen(input.worldPos);
    float3 albedo = color.rgb / max(color.a, 0.0001);
    float specular = (input.kind & 128u) != 0u ? 0.0 : isOpaque ? 0.45 : 0.55;
    float3 lit = applySpriteLighting(albedo, input.worldPos, normalize(input.worldNormal), isOutdoor, specular, emissive);
    if (isOpaque) {
        // Opaque doors seal the plane even when their chosen texture contains alpha.
        float3 shaded = lerp(lit, sceneShading.yzw, fog);
        return float4(shaded * visibility, visibility);
    }
    return float4(lerp(lit * color.a, sceneShading.yzw * color.a, fog) * visibility, color.a * visibility);
}
