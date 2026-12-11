// Native SDL GPU shaders. Uniforms and resources follow SDL's register-space conventions.
struct Camera { float2 position; float2 direction; float2 plane; float2 screenSize; float4 look; float4 columns; };
struct MapInfo { uint width; uint height; uint spriteCount; float roadLaneWidth; };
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
cbuffer CameraBuffer : register(b0,space3) { Camera camera; };
cbuffer MapBuffer : register(b1,space3) { MapInfo mapInfo; };
cbuffer SkyBuffer : register(b2,space3) { float4 skySettings; float4 sceneShading; };
cbuffer LightEnvBuffer : register(b3,space3) { LightEnvironment lightEnv; };
Texture2DArray<float4> wallTextures : register(t0,space2);
SamplerState wallSampler : register(s0,space2);
Texture2DArray<float4> repeatedTextures : register(t1,space2);
SamplerState surfaceSampler : register(s1,space2);
Texture2D<float4> skyTexture : register(t2,space2);
SamplerState skySampler : register(s2,space2);
StructuredBuffer<RayHit> rayHits : register(t3,space2);
StructuredBuffer<RenderCell> worldMap : register(t4,space2);
StructuredBuffer<WallMaterial> materials : register(t5,space2);
StructuredBuffer<float2> roadMarkings : register(t6,space2);
StructuredBuffer<GpuLight> lights : register(t7,space2);
StructuredBuffer<UpperCell> upperMap : register(t8,space2);

float4 sampleTexture(uint layer, float2 uv, float2 gradientX, float2 gradientY, bool repeat) {
    if (layer == 0xffffffffu || layer >= uint(sceneShading.x)) {
        return float4(1.0, 0.0, 1.0, 1.0);
    }
    if (repeat) {
        return repeatedTextures.SampleGrad(surfaceSampler,float3(uv,layer),gradientX,gradientY);
    }
    return wallTextures.SampleGrad(wallSampler,float3(uv,layer),gradientX,gradientY);
}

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

float3 applyLighting(float3 albedo, float3 worldPos, float3 normal, bool isOutdoor, float specMask) {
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
        float ndotl = max(dot(normal, L), 0.0);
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
            float ndotl = max(dot(normal, L), 0.0);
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
                float3 R = reflect(-V, normal);
                float denom = dot(R, areaNormal);
                float3 specPoint = closestPoint;
                if (abs(denom) > 0.001) {
                    float tPlane = dot(center - worldPos, areaNormal) / denom;
                    if (tPlane > 0.0) {
                        float3 relHit = (worldPos + R * tPlane) - center;
                        specPoint = center + areaRight * clamp(dot(relHit, areaRight), -halfW, halfW)
                                           + areaUp * clamp(dot(relHit, areaUp), -halfH, halfH);
                    }
                }
                float3 Lspec = normalize(specPoint - worldPos);
                float3 H = normalize(Lspec + V);
                float spec = pow(max(dot(normal, H), 0.0), specPower) * specIntensity;
                specularSum += radiant * spec;
            }
        } else {
            float3 delta = light.positionRange.xyz - worldPos;
            float distSq = dot(delta, delta);
            if (distSq >= range * range) { continue; }
            float dist = sqrt(max(distSq, 1e-6));
            float3 L = delta / dist;
            float ndotl = max(dot(normal, L), 0.0);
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
    float3 over = max(lit - 0.85, 0.0);
    return min(lit, 0.85) + 0.15 * tanh(over / 0.15);
}

float fogAmount(float distance) {
    if (camera.look.z <= 0.0) { return 0.0; }
    return smoothstep(camera.look.w, camera.look.z, distance);
}

float3 skyColor(float2 position) {
    if (skySettings.y == 0.0) { return float3(0.0, 0.0, 0.0); }
    float pi = 3.141592653589793;
    float focalLength = camera.screenSize.x / (2.0 * length(camera.plane));
    float2 ray = camera.direction + camera.plane * (2.0 * position.x / camera.screenSize.x - 1.0);
    float horizon = camera.screenSize.y * 0.5 + tan(camera.look.x) * focalLength;
    float vertical = (horizon - position.y) / focalLength;
    float horizontalLength = length(ray);
    float2 uv = float2(atan2(ray.y, ray.x) / (2.0 * pi) + 0.5 + skySettings.x,
                   atan2(horizontalLength, vertical) / pi);
    // Differentiate before horizontal wrapping to keep the panorama seam crisp.
    float2 rayStep = camera.plane * (2.0 / camera.screenSize.x);
    float lengthSquared = dot(ray, ray);
    float totalSquared = lengthSquared + vertical * vertical;
    float2 gradientX = float2((ray.x * rayStep.y - ray.y * rayStep.x) / (lengthSquared * 2.0 * pi),
        vertical * dot(ray, rayStep) / (horizontalLength * totalSquared * pi));
    float2 gradientY = float2(0.0, horizontalLength / (totalSquared * focalLength * pi));
    float3 color = skyTexture.SampleGrad(skySampler,uv,gradientX,gradientY).rgb * (lightEnv.skyTint.rgb * lightEnv.sunColor.w);
    if (camera.look.z <= 0.0) { return color; }
    // Fade the panorama around the horizon so the distant ground has no seam.
    float haze = 1.0 - smoothstep(2.0 / camera.look.z, 8.0 / camera.look.z, abs(vertical) / horizontalLength);
    return lerp(color, sceneShading.yzw, haze);
}

float roadStroke(float distance, float slope, float halfWidth, float2 gradientX, float2 gradientY) {
    float normalScale = sqrt(1.0 + slope * slope);
    float footprint = abs(gradientX.x - slope * gradientX.y) + abs(gradientY.x - slope * gradientY.y);
    float aa = max(0.002, 0.5 * footprint);
    float width = halfWidth * normalScale;
    return (1.0 - smoothstep(width - aa, width + aa, abs(distance))) * min(1.0, width / aa);
}

float3 roadBand(uint row, uint offset) {
    float2 sample = roadMarkings[offset + row];
    if (sample.y == 0.0) return float3(0.0, 0.0, 0.0);
    float2 previous = roadMarkings[offset + max(row, 1u) - 1u];
    float2 next = roadMarkings[offset + min(row + 1u, mapInfo.height)];
    // The span along X grows on a curve, but its width across the road remains fixed.
    float slope = previous.y > 0.0 && next.y > 0.0 ?
        ((next.x - next.y) - (previous.x - previous.y)) * 0.5 : 0.0;
    float scale = sqrt(1.0 + slope * slope);
    return float3(sample.x, sample.y * scale, mapInfo.roadLaneWidth * scale);
}

float edgePaint(float x, float edge, float slope, float halfWidth, float3 other,
    float2 gradientX, float2 gradientY) {
    // Fade the shoulder paint at the opening between the ramp and the highway.
    float exposed = other.y > 0.0 ? smoothstep(-0.35, 0.35, abs(edge - other.x) - other.y) : 1.0;
    return exposed * roadStroke(x - edge, slope, halfWidth, gradientX, gradientY);
}

float3 sampleBand(uint row, uint index, float fraction, out float3 slope) {
    uint offset = (mapInfo.height + 1u) * index;
    float3 start = roadBand(row, offset);
    float3 end = roadBand(row + 1, offset);
    slope = start.y > 0.0 && end.y > 0.0 ? end - start : float3(0.0, 0.0, 0.0);
    return start + slope * fraction;
}

float3 carriagewayPaint(float2 position, float3 road, float3 slope, float3 ramp, float3 rampSlope,
    float2 medianVisibility, float dash, float dashAa, float2 gradientX, float2 gradientY) {
    if (road.y <= 0.0) return float3(0.0, 0.0, 0.0);
    // Match GeneratedHighway: fixed-width lanes and a paved shoulder for any unfinished lane.
    float laneCount = floor((2.0 * road.y + 0.0125 * road.z) / road.z);
    float left = road.x - road.y;
    float leftSlope = slope.x - slope.y;
    float right = left + laneCount * road.z;
    float rightSlope = leftSlope + laneCount * slope.z;
    float x = position.x;
    float edgeCoverage = max(
        edgePaint(x, left, leftSlope, 0.020, ramp, gradientX, gradientY) * medianVisibility.x,
        edgePaint(x, right, rightSlope, 0.020, ramp, gradientX, gradientY) * medianVisibility.y);
    if (ramp.y > 0.0) {
        edgeCoverage = max(edgeCoverage, edgePaint(x, ramp.x - ramp.y, rampSlope.x - rampSlope.y, 0.020, road, gradientX, gradientY));
        edgeCoverage = max(edgeCoverage, edgePaint(x, ramp.x + ramp.y, rampSlope.x + rampSlope.y, 0.020, road, gradientX, gradientY));
    }

    float laneBoundary = round((x - left) / road.z);
    float divider = left + laneBoundary * road.z;
    float dividerCoverage = laneBoundary > 0.0 && laneBoundary < laneCount ?
        roadStroke(x - divider, leftSlope + laneBoundary * slope.z, 0.020, gradientX, gradientY) : 0.0;
    float shoulder = smoothstep(0.05, 0.3, x - right) *
        smoothstep(0.05, 0.3, road.x + road.y - x);
    float stripe = abs(frac((position.y + x - right) / 2.0 + 0.5) - 0.5) * 2.0;
    float hatch = shoulder * (1.0 - smoothstep(0.06, 0.16 + dashAa, stripe));
    return float3(dividerCoverage * dash, edgeCoverage, hatch);
}

float3 lanePaint(float3 surface, float2 position, uint row, float2 gradientX, float2 gradientY) {
    float fraction = frac(position.y);
    float3 mainSlope, rampSlope, opposingSlope, opposingRampSlope;
    float3 road = sampleBand(row, 0u, fraction, mainSlope);
    float3 ramp = sampleBand(row, 1u, fraction, rampSlope);
    float3 opposing = sampleBand(row, 2u, fraction, opposingSlope);
    float3 opposingRamp = sampleBand(row, 3u, fraction, opposingRampSlope);
    // Windows shift by whole sections, preserving the four-tile dash period.
    float dashDistance = abs(frac(position.y * 0.25 + 0.5) - 0.5) * 4.0;
    float dashAa = max(0.01, 0.5 * (abs(gradientX.y) + abs(gradientY.y)));
    float dash = 1.0 - smoothstep(0.50 - dashAa, 0.50 + dashAa, dashDistance);

    float hasOpposing = opposing.y > 0.0 ? 1.0 : 0.0;
    float yellowCoverage = 0.0;
    if (hasOpposing > 0.0) {
        float mainEdge = road.x - road.y;
        float opposingEdge = opposing.x + opposing.y;
        float mainEdgeSlope = mainSlope.x - mainSlope.y;
        float opposingEdgeSlope = opposingSlope.x + opposingSlope.y;
        // Two solid yellow lines mark the center of the undivided highway.
        float undivided = 1.0 - smoothstep(1.2, 1.5, mainEdge - opposingEdge);
        float centerOffset = position.x - (mainEdge + opposingEdge) * 0.5;
        float centerSlope = (mainEdgeSlope + opposingEdgeSlope) * 0.5;
        float lineOffset = 0.075 * sqrt(1.0 + centerSlope * centerSlope);
        float centerLines = max(
            roadStroke(centerOffset - lineOffset, centerSlope, 0.038, gradientX, gradientY),
            roadStroke(centerOffset + lineOffset, centerSlope, 0.038, gradientX, gradientY));
        float medianEdges = max(
            edgePaint(position.x, mainEdge + 0.06, mainEdgeSlope, 0.040, ramp, gradientX, gradientY),
            edgePaint(position.x, opposingEdge - 0.06, opposingEdgeSlope, 0.040, opposingRamp, gradientX, gradientY));
        yellowCoverage = lerp(medianEdges, centerLines, undivided);
    }

    float3 marks = max(carriagewayPaint(position, road, mainSlope, ramp, rampSlope,
        float2(1.0 - hasOpposing, 1.0), dash, dashAa, gradientX, gradientY),
        carriagewayPaint(position, opposing, opposingSlope, opposingRamp, opposingRampSlope,
        float2(1.0, 0.0), dash, dashAa, gradientX, gradientY));
    float3 painted = lerp(surface, float3(0.66, 0.46, 0.23), marks.z * 0.55);
    painted = lerp(painted, float3(0.82, 0.79, 0.69), max(marks.x * 0.90, marks.y * 0.84));
    return lerp(painted, float3(1.0, 0.84, 0.16), yellowCoverage);
}

struct UpperHit {
    bool hit;
    bool isSoffit;
    float distance;
    float hitZ;
    float wallU;
    uint cellIndex;
    uint side;
};

UpperHit traceUpper(float2 rayDir, float focalLength, float horizonOffset, float cameraHeight, float ceilingDepth, float maxDistance) {
    UpperHit result;
    result.hit = false;
    result.isSoffit = false;
    result.distance = 1e30;
    result.hitZ = 1.0;
    result.wallU = 0.0;
    result.cellIndex = 0u;
    result.side = 0u;

    float maxUpper = skySettings.z;
    if (maxUpper <= 1.0 || horizonOffset >= -0.0001) {
        return result;
    }

    float slopeZ = -horizonOffset / focalLength;
    float maxUpperDist = (maxUpper - cameraHeight) / slopeZ;
    float limit = min(maxDistance, maxUpperDist);
    if (limit <= ceilingDepth) {
        return result;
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
            float dExit = min(min(sideDistX, sideDistY), limit);
            float zExit = cameraHeight + dExit * slopeZ;
            if (upper.bottomZ <= 1.0001) {
                result.hit = true;
                result.isSoffit = true;
                result.distance = ceilingDepth;
                result.hitZ = 1.0;
                result.cellIndex = idx;
                return result;
            }
            if (zExit >= upper.bottomZ) {
                float dSoffit = (upper.bottomZ - cameraHeight) / slopeZ;
                if (dSoffit <= limit) {
                    result.hit = true;
                    result.isSoffit = true;
                    result.distance = dSoffit;
                    result.hitZ = upper.bottomZ;
                    result.cellIndex = idx;
                    return result;
                }
            }
        }
    }

    [loop]
    for (uint i = 0u; i < 128u; i++) {
        float dEntry;
        uint side;
        if (sideDistX < sideDistY) {
            dEntry = sideDistX;
            sideDistX += deltaDistX;
            mapX += stepX;
            side = 0u;
        } else {
            dEntry = sideDistY;
            sideDistY += deltaDistY;
            mapY += stepY;
            side = 1u;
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
            float hitCoord = choose(
                camera.position.x + dEntry * rayDir.x,
                camera.position.y + dEntry * rayDir.y,
                side == 0u
            );
            float u = frac(hitCoord);
            if ((side == 0u && rayDir.x > 0.0) || (side == 1u && rayDir.y < 0.0)) {
                u = 1.0 - u;
            }
            result.hit = true;
            result.isSoffit = false;
            result.distance = dEntry;
            result.hitZ = zEntry;
            result.wallU = u;
            result.cellIndex = idx;
            result.side = side;
            return result;
        }

        if (zEntry < upper.bottomZ) {
            float dExit = min(min(sideDistX, sideDistY), limit);
            float zExit = cameraHeight + dExit * slopeZ;
            if (zExit >= upper.bottomZ) {
                float dSoffit = (upper.bottomZ - cameraHeight) / slopeZ;
                if (dSoffit <= limit) {
                    result.hit = true;
                    result.isSoffit = true;
                    result.distance = dSoffit;
                    result.hitZ = upper.bottomZ;
                    result.cellIndex = idx;
                    return result;
                }
            }
        }
    }
    return result;
}

float4 shadeUpperHit(UpperHit upperHit, float2 position, float2 rayDir, float focalLength, float horizonOffset) {
    float rayLen = length(rayDir);
    float worldDistance = upperHit.distance * rayLen;
    if (upperHit.isSoffit) {
        RenderCell cell = worldMap[upperHit.cellIndex];
        float2 soffitXY = camera.position + rayDir * upperHit.distance;
        float2 gradX = camera.plane * (2.0 * upperHit.distance / camera.screenSize.x);
        float2 gradY = -rayDir * (upperHit.distance / horizonOffset);
        float4 surface = sampleTexture(cell.ceilingLayer, frac(soffitXY), gradX, gradY, true);
        float3 worldPos3 = float3(soffitXY.x, soffitXY.y, upperHit.hitZ);
        float3 surfaceNormal = float3(0.0, 0.0, -1.0);
        float3 litSurface = applyLighting(surface.rgb, worldPos3, surfaceNormal, false, 0.30);
        return float4(lerp(litSurface, sceneShading.yzw, fogAmount(worldDistance)), 1.0);
    }

    UpperCell upper = upperMap[upperHit.cellIndex];
    WallMaterial material = materials[upper.materialIndex];
    uint layer = choose(material.east, material.west, rayDir.x > 0.0);
    if (upperHit.side == 1u) {
        layer = choose(material.south, material.north, rayDir.y > 0.0);
    }

    float2 rayStep = camera.plane * (2.0 / camera.screenSize.x);
    float rayNormal = choose(rayDir.y, rayDir.x, upperHit.side == 0u);
    float stepNormal = choose(rayStep.y, rayStep.x, upperHit.side == 0u);
    float rayAlong = choose(rayDir.x, rayDir.y, upperHit.side == 0u);
    float stepAlong = choose(rayStep.x, rayStep.y, upperHit.side == 0u);
    float distanceStep = -upperHit.distance * stepNormal / rayNormal;
    float wallUStep = upperHit.distance * stepAlong + distanceStep * rayAlong;
    if ((upperHit.side == 0u && rayDir.x > 0.0) || (upperHit.side == 1u && rayDir.y < 0.0)) {
        wallUStep = -wallUStep;
    }

    float wallV;
    float vScale;
    bool repeat;
    if (upper.verticalTileScale > 0.0) {
        wallV = 1.0 - frac((upperHit.hitZ - upper.bottomZ) / upper.verticalTileScale);
        vScale = 1.0 / upper.verticalTileScale;
        repeat = true;
    } else {
        float span = max(upper.topZ - upper.bottomZ, 0.001);
        wallV = saturate((upper.topZ - upperHit.hitZ) / span);
        vScale = 1.0 / span;
        repeat = false;
    }

    float2 gradX = float2(wallUStep, (horizonOffset * distanceStep / focalLength) * vScale);
    float2 gradY = float2(0.0, (upperHit.distance / focalLength) * vScale);
    float4 texel = sampleTexture(layer, float2(upperHit.wallU, wallV), gradX, gradY, repeat);
    float3 color = texel.rgb;
    bool missing = all(color == float3(1.0, 0.0, 1.0));
    if (!missing) {
        float2 hitXY = camera.position + rayDir * upperHit.distance;
        float3 wallNormal = upperHit.side == 0u
            ? float3(rayDir.x > 0.0 ? -1.0 : 1.0, 0.0, 0.0)
            : float3(0.0, rayDir.y > 0.0 ? -1.0 : 1.0, 0.0);
        float3 wallPos = float3(hitXY.x, hitXY.y, upperHit.hitZ);
        bool isOutdoor = isPointSkyOpen(wallPos + wallNormal * 0.05);
        color = applyLighting(color, wallPos, wallNormal, isOutdoor, 0.35);
        if ((lightEnv.countsAndFlags.y & 4u) != 0u && upperHit.side == 1u) {
            color *= 0.5;
        }
    }
    return float4(lerp(color, sceneShading.yzw, fogAmount(worldDistance)), 1.0);
}

float4 floorCeilingColor(float2 position) {
    float focalLength = camera.screenSize.x / (2.0 * length(camera.plane));
    float horizon = camera.screenSize.y * 0.5 + tan(camera.look.x) * focalLength;
    float horizonOffset = position.y - horizon;
    if (abs(horizonOffset) < 0.0001) {
        if (camera.look.z > 0.0) { return float4(sceneShading.yzw, 1.0); }
        return float4(skyColor(position), 1.0);
    }
    float cameraHeight = 0.5 + camera.look.y;
    bool isFloor = horizonOffset > 0.0;
    float planeDistance = choose(1.0 - cameraHeight, cameraHeight, isFloor);
    float distance = focalLength * planeDistance / abs(horizonOffset);
    float cameraX = 2.0 * position.x / camera.screenSize.x - 1.0;
    float2 rayDir = camera.direction + camera.plane * cameraX;
    float rayLen = length(rayDir);
    float worldDistance = distance * rayLen;
    if (camera.look.z > 0.0 && worldDistance >= camera.look.z) {
        return float4(sceneShading.yzw, 1.0);
    }
    float2 worldPosition = camera.position + rayDir * distance;
    // Surface textures belong to the projected cell, not the camera's current tile.
    if (any(worldPosition < float2(0.0, 0.0)) ||
        worldPosition.x >= float(mapInfo.width) || worldPosition.y >= float(mapInfo.height)) {
        if (!isFloor && skySettings.y != 0.0) { return float4(skyColor(position), 1.0); }
        return float4(1.0, 0.0, 1.0, 1.0);
    }
    uint2 tile = uint2(worldPosition);
    RenderCell cell = worldMap[tile.y * mapInfo.width + tile.x];
    if (!isFloor && (cell.flags & 4u) != 0u) {
        if (skySettings.z > 1.0) {
            float rayLimit = camera.look.z > 0.0 ? camera.look.z / rayLen : 1e30;
            UpperHit upperHit = traceUpper(rayDir, focalLength, horizonOffset, cameraHeight, distance, rayLimit);
            if (upperHit.hit) {
                return shadeUpperHit(upperHit, position, rayDir, focalLength, horizonOffset);
            }
        }
        return float4(skyColor(position), 1.0);
    }
    uint layer = choose(cell.ceilingLayer, cell.floorLayer, isFloor);
    // Gradients of the continuous world coordinates, before frac() wraps at tile seams.
    float2 gradientX = camera.plane * (2.0 * distance / camera.screenSize.x);
    float2 gradientY = -rayDir * (distance / horizonOffset);
    float4 surface = sampleTexture(layer, frac(worldPosition), gradientX, gradientY, true);
    if (isFloor && mapInfo.roadLaneWidth > 0.0 && (cell.flags & 2u) == 0u) {
        surface.rgb = lanePaint(surface.rgb, worldPosition, tile.y, gradientX, gradientY);
    }
    float3 worldPos3 = float3(worldPosition.x, worldPosition.y, isFloor ? 0.0 : 1.0);
    float3 surfaceNormal = isFloor ? float3(0.0, 0.0, 1.0) : float3(0.0, 0.0, -1.0);
    bool isOutdoor = isFloor && isCellSkyOpen(worldPosition);
    float specMask = isFloor ? 1.0 : 0.30;
    if (!isFloor && surface.a < 1.0) {
        // Tile textures are uploaded with premultiplied alpha.
        float3 albedo = surface.rgb / max(surface.a, 0.0001);
        float3 lit = applyLighting(albedo, worldPos3, surfaceNormal, false, specMask);
        float3 color = lit * surface.a + skyColor(position) * (1.0 - surface.a);
        return float4(lerp(color, sceneShading.yzw, fogAmount(worldDistance)), 1.0);
    }
    float3 litSurface = applyLighting(surface.rgb, worldPos3, surfaceNormal, isOutdoor, specMask);
    return float4(lerp(litSurface, sceneShading.yzw, fogAmount(worldDistance)), 1.0);
}

float4 main(float4 pixel : SV_Position) : SV_Target0 {
    // Packed target pixels correspond to full-resolution pixel-center rays.
    float2 position = pixel.xy;
    if (uint(pixel.x) % uint(camera.columns.x) != uint(camera.columns.y)) discard;
    uint x = uint(position.x);

    if (x >= uint(camera.screenSize.x)) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    RayHit hit = rayHits[x];

    if (hit.hitCell == 0u || hit.distance <= 0.0) {
        return floorCeilingColor(position);
    }

    RenderCell cell = worldMap[hit.hitCell - 1u];
    if ((cell.flags & 2u) == 0u) {
        return floorCeilingColor(position);
    }
    // An opaque door already stopped this exact pixel-center ray. Draw its
    // panel here as well as in the sprite pass so subpixel triangle edge
    // rounding cannot expose the floor behind a ray-blocking door.
    bool isDoor = (cell.flags & 8u) != 0u;
    float screenHeight = camera.screenSize.y;
    // Use the same focal length as horizontal ray projection so unit tiles stay square.
    float focalLength = camera.screenSize.x / (2.0 * length(camera.plane));
    float lineHeight = focalLength / hit.distance;
    float horizon = screenHeight * 0.5 + tan(camera.look.x) * focalLength;
    float wallCenter = horizon + camera.look.y * lineHeight;

    float drawStart = max(
        0.0,
        -lineHeight * 0.5 + wallCenter
    );

    float drawEnd = min(
        screenHeight,
        lineHeight * 0.5 + wallCenter
    );

    float y = position.y;

    if (y < drawStart || y >= drawEnd) {
        return floorCeilingColor(position);
    }

    // Use the full projected wall, even when its top is above the screen.
    float wallV = (y - wallCenter) / lineHeight + 0.5;
    // Side 0 crosses an X face; side 1 crosses a Y face.
    float cameraX = 2.0 * position.x / camera.screenSize.x - 1.0;
    float2 rayDir = camera.direction + camera.plane * cameraX;
    WallMaterial material = materials[cell.materialIndex];
    uint layer = choose(material.east, material.west, rayDir.x > 0.0);
    if (hit.side == 1u) {
        layer = choose(material.south, material.north, rayDir.y > 0.0);
    }
    // Differentiate this wall plane analytically. Neighboring rays may hit a different
    // tile or face, so derivatives of the wrapped wallU would pick incorrect mip levels.
    float2 rayStep = camera.plane * (2.0 / camera.screenSize.x);
    float rayNormal = choose(rayDir.y, rayDir.x, hit.side == 0u);
    float stepNormal = choose(rayStep.y, rayStep.x, hit.side == 0u);
    float rayAlong = choose(rayDir.x, rayDir.y, hit.side == 0u);
    float stepAlong = choose(rayStep.x, rayStep.y, hit.side == 0u);
    float distanceStep = -hit.distance * stepNormal / rayNormal;
    float wallUStep = hit.distance * stepAlong + distanceStep * rayAlong;
    if (!isDoor && ((hit.side == 0u && rayDir.x > 0.0) || (hit.side == 1u && rayDir.y < 0.0))) {
        wallUStep = -wallUStep;
    }
    float2 gradientX = float2(wallUStep, (y - horizon) * distanceStep / focalLength);
    float2 gradientY = float2(0.0, 1.0 / lineHeight);
    float4 texel = sampleTexture(layer, float2(hit.wallU, wallV), gradientX, gradientY, false);
    float3 color = texel.rgb;
    if (isDoor) { color /= max(texel.a, 0.0001); }
    bool missing = all(color == float3(1.0, 0.0, 1.0));
    if (!missing) {
        float2 hitXY = camera.position + rayDir * hit.distance;
        float3 wallNormal = hit.side == 0u
            ? float3(rayDir.x > 0.0 ? -1.0 : 1.0, 0.0, 0.0)
            : float3(0.0, rayDir.y > 0.0 ? -1.0 : 1.0, 0.0);
        float3 wallPos = float3(hitXY.x, hitXY.y, saturate(1.0 - wallV));
        bool isOutdoor = isCellSkyOpen(hitXY + wallNormal.xy * 0.05);
        color = applyLighting(color, wallPos, wallNormal, isOutdoor, 0.45);
        if ((lightEnv.countsAndFlags.y & 4u) != 0u && !isDoor && hit.side == 1u) {
            color *= 0.5;
        }
    }
    return float4(lerp(color, sceneShading.yzw, fogAmount(hit.distance * length(rayDir))), 1.0);
}
