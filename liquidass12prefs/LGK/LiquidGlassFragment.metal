
//
//  LiquidGlassFragment.metal
//  LiquidGlass
//
//  Created by Alexey Demin on 2025-12-05.
//

#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;

#define PI M_PI_F

constant float refractiveIndexRed = 1.0f - 0.02f;
constant float refractiveIndexGreen = 1.0f;
constant float refractiveIndexBlue = 1.0f + 0.02f;

struct VertexOutput {
    float4 position [[position]];
    half2 uv;
};

constant int maxRectangles = 16;

struct ShaderUniforms {
    float2 resolution;
    float contentsScale;
    float2 touchPoint;
    float shapeMergeSmoothness;
    float cornerRadius;
    float cornerRoundnessExponent;
    float4 materialTint;
    float glassThickness;
    float refractiveIndex;
    float dispersionStrength;
    float fresnelDistanceRange;
    float fresnelIntensity;
    float fresnelEdgeSharpness;
    float glareDistanceRange;
    float glareAngleConvergence;
    float glareOppositeSideBias;
    float glareIntensity;
    float glareEdgeSharpness;
    float glareDirectionOffset;
    float saturation;                 // 1 = unchanged (from the tweak settings)
    int rectangleCount;
    float4 rectangles[maxRectangles];
};

constant sampler textureSampler(
    filter::linear,
    mag_filter::linear,
    min_filter::linear,
    address::clamp_to_edge
);

float circleSDF(float2 point, float radius) {
    return length(point) - radius;
}

float3 superellipseSDF(float2 point, float scale, float exponent, constant ShaderUniforms& uniforms) {
    point /= scale;
    float2 signedPoint = sign(point);
    float2 absPoint = abs(point);
    float sumPowers = pow(absPoint.x, exponent) + pow(absPoint.y, exponent);
    float2 gradient = signedPoint * pow(absPoint, float2(exponent - 1.0f)) * pow(sumPowers, 1.0f / exponent - 1.0f);

    point = abs(point);
    if (point.y > point.x) {
        point = point.yx;
    }

    exponent = 2.0f / exponent;
    float sideSign = 1.0f;
    float minDistanceSquared = 1e20f;
    const int segmentCount = 24;
    float2 previousQuadrantPoint = float2(1.0f, 0.0f);

    for (int i = 1; i < segmentCount; ++i) {
        float segmentParam = float(i) / float(segmentCount - 1);
        float2 quadrantPoint = float2(
            pow(cos(segmentParam * PI / 4.0f), exponent),
            pow(sin(segmentParam * PI / 4.0f), exponent)
        );

        float2 pointA = point - previousQuadrantPoint;
        float2 pointB = quadrantPoint - previousQuadrantPoint;
        float2 perpendicular = pointA - pointB * clamp(dot(pointA, pointB) / dot(pointB, pointB), 0.0f, 1.0f);
        float distSq = dot(perpendicular, perpendicular);

        if (distSq < minDistanceSquared) {
            minDistanceSquared = distSq;
            sideSign = pointA.x * pointB.y - pointA.y * pointB.x;
        }

        previousQuadrantPoint = quadrantPoint;
    }

    return float3(sqrt(minDistanceSquared) * sign(sideSign) * scale, gradient);
}

float superellipseCornerSDF(float2 point, float radius, float exponent) {
    point = abs(point);
    float value = pow(pow(point.x, exponent) + pow(point.y, exponent), 1.0f / exponent);
    return value - radius;
}

float roundedRectangleSDF(float2 fragmentCoord, float4 rect, float cornerRadius, float roundnessExponent, constant ShaderUniforms& uniforms) {
    float2 rectOriginPx = rect.xy * uniforms.contentsScale;
    float2 rectSizePx = rect.zw * uniforms.contentsScale;
    float scaledCornerRadius = cornerRadius * uniforms.contentsScale;

    float2 rectCenterPx = rectOriginPx + rectSizePx * 0.5f;
    float2 point = fragmentCoord - rectCenterPx;

    float2 halfExtents = rectSizePx * 0.5f;
    float2 edgeDistance = abs(point) - halfExtents;

    float surfaceDistance;

    if (edgeDistance.x > -scaledCornerRadius && edgeDistance.y > -scaledCornerRadius) {
        float2 cornerCenter = sign(point) * (halfExtents - float2(scaledCornerRadius));
        float2 cornerRelativePoint = point - cornerCenter;
        surfaceDistance = superellipseCornerSDF(cornerRelativePoint, scaledCornerRadius, roundnessExponent);
    } else {
        surfaceDistance = min(max(edgeDistance.x, edgeDistance.y), 0.0f) + length(max(edgeDistance, 0.0f));
    }

    return surfaceDistance;
}

float smoothUnion(float distanceA, float distanceB, float smoothness) {
    float hermite = clamp(0.5f + 0.5f * (distanceB - distanceA) / smoothness, 0.0f, 1.0f);
    return mix(distanceB, distanceA, hermite) - smoothness * hermite * (1.0f - hermite);
}

float primaryShapeSDF(float2 fragmentCoord, constant ShaderUniforms& uniforms) {
    float combinedDistance = 1e10f;

    for (int i = 0; i < uniforms.rectangleCount && i < maxRectangles; ++i) {
        float4 rect = uniforms.rectangles[i];

        if (rect.z <= 0.0f || rect.w <= 0.0f) continue;

        float rectDistance = roundedRectangleSDF(
            fragmentCoord,
            rect,
            uniforms.cornerRadius,
            uniforms.cornerRoundnessExponent,
            uniforms
        );

        float normalizedRectDist = rectDistance / uniforms.resolution.y;

        if (i == 0) {
            combinedDistance = normalizedRectDist;
        } else {
            combinedDistance = smoothUnion(combinedDistance, normalizedRectDist, uniforms.shapeMergeSmoothness);
        }
    }

    return combinedDistance;
}

float2 computeSurfaceNormal(float2 fragmentCoord, constant ShaderUniforms& uniforms) {
    float2 epsilon = float2(
        max(abs(dfdx(fragmentCoord.x)), 0.0001f),
        max(abs(dfdy(fragmentCoord.y)), 0.0001f)
    );

    float2 gradient = float2(
        primaryShapeSDF(fragmentCoord + float2(epsilon.x, 0.0f), uniforms) -
        primaryShapeSDF(fragmentCoord - float2(epsilon.x, 0.0f), uniforms),
        primaryShapeSDF(fragmentCoord + float2(0.0f, epsilon.y), uniforms) -
        primaryShapeSDF(fragmentCoord - float2(0.0f, epsilon.y), uniforms)
    ) / (2.0f * epsilon);

    return gradient * 1.414213562f * 1000.0f;
}

float2 computeIsotropicNormal(float2 fragmentCoord, constant ShaderUniforms& uniforms) {
    float epsilon = 0.7071f * 0.0005f;
    float2 offset1 = float2(1.0f, 1.0f);
    float2 offset2 = float2(-1.0f, 1.0f);
    float2 offset3 = float2(1.0f, -1.0f);
    float2 offset4 = float2(-1.0f, -1.0f);

    return normalize(
        offset1 * primaryShapeSDF(fragmentCoord + epsilon * offset1, uniforms) +
        offset2 * primaryShapeSDF(fragmentCoord + epsilon * offset2, uniforms) +
        offset3 * primaryShapeSDF(fragmentCoord + epsilon * offset3, uniforms) +
        offset4 * primaryShapeSDF(fragmentCoord + epsilon * offset4, uniforms)
    );
}

float2 computeCentralNormal(float2 fragmentCoord, constant ShaderUniforms& uniforms) {
    float epsilon = 0.0005f;
    float2 offset = float2(epsilon, 0.0f);

    float dx = primaryShapeSDF(fragmentCoord + offset.xy, uniforms) -
               primaryShapeSDF(fragmentCoord - offset.xy, uniforms);
    float dy = primaryShapeSDF(fragmentCoord + offset.yx, uniforms) -
               primaryShapeSDF(fragmentCoord - offset.yx, uniforms);

    return normalize(float2(dx, dy));
}

constant float3 d65WhitePoint = float3(0.95045592705f, 1.0f, 1.08905775076f);
constant float3 whiteReference = d65WhitePoint;

constant float3x3 rgbToXyzMatrix = float3x3(
    float3(0.4124f, 0.3576f, 0.1805f),
    float3(0.2126f, 0.7152f, 0.0722f),
    float3(0.0193f, 0.1192f, 0.9505f)
);

constant float3x3 xyzD65ToD50Matrix = float3x3(
    float3(1.0479298208405488f, 0.022946793341019088f, -0.05019222954313557f),
    float3(0.029627815688159344f, 0.990434484573249f, -0.01707382502938514f),
    float3(-0.009243058152591178f, 0.015055144896577895f, 0.7518742899580008f)
);

constant float3x3 xyzToRgbMatrix = float3x3(
    float3(3.2406255f, -1.537208f, -0.4986286f),
    float3(-0.9689307f, 1.8757561f, 0.0415175f),
    float3(0.0557101f, -0.2040211f, 1.0569959f)
);

constant float3x3 xyzD50ToD65Matrix = float3x3(
    float3(0.9554734527042182f, -0.023098536874261423f, 0.0632593086610217f),
    float3(-0.028369706963208136f, 1.0099954580058226f, 0.021041398966943008f),
    float3(0.012314001688319899f, -0.020507696433477912f, 1.3303659366080753f)
);

float linearizeSRGB(float channel) {
    return channel > 0.04045f ? pow((channel + 0.055f) / 1.055f, 2.4f) : channel / 12.92f;
}

float gammaCorrectSRGB(float linear) {
    return linear <= 0.0031308f ? 12.92f * linear : 1.055f * pow(linear, 0.41666666666f) - 0.055f;
}

float3 linearRgbToXyz(float3 linearRgb) {
    return (whiteReference.x == d65WhitePoint.x) ? linearRgb * rgbToXyzMatrix : linearRgb * rgbToXyzMatrix * xyzD65ToD50Matrix;
}

half3 srgbToLinear(half3 srgb) {
    return half3(linearizeSRGB(srgb.x), linearizeSRGB(srgb.y), linearizeSRGB(srgb.z));
}

half3 linearToSrgb(half3 linear) {
    return half3(gammaCorrectSRGB(linear.x), gammaCorrectSRGB(linear.y), gammaCorrectSRGB(linear.z));
}

float3 srgbToXyz(half3 srgb) {
    return linearRgbToXyz(float3(srgbToLinear(srgb)));
}

float xyzToLabNonlinear(float normalizedX) {
    return normalizedX > 0.00885645167f ? pow(normalizedX, 1.0f / 3.0f) : 7.78703703704f * normalizedX + 0.13793103448f;
}

float3 xyzToLab(float3 xyz) {
    float3 scaledXyz = xyz / whiteReference;
    scaledXyz = float3(
        xyzToLabNonlinear(scaledXyz.x),
        xyzToLabNonlinear(scaledXyz.y),
        xyzToLabNonlinear(scaledXyz.z)
    );

    return float3(
        116.0f * scaledXyz.y - 16.0f,
        500.0f * (scaledXyz.x - scaledXyz.y),
        200.0f * (scaledXyz.y - scaledXyz.z)
    );
}

float3 srgbToLab(half3 srgb) {
    return xyzToLab(srgbToXyz(srgb));
}

float3 labToLch(float3 lab) {
    float chroma = sqrt(dot(lab.yz, lab.yz));
    float hueDegrees = atan2(lab.z, lab.y) * (180.0f / PI);
    return float3(lab.x, chroma, hueDegrees);
}

float3 srgbToLch(half3 srgb) {
    return labToLch(srgbToLab(srgb));
}

float3 xyzToLinearRgb(float3 xyz) {
    return (whiteReference.x == d65WhitePoint.x) ? xyz * xyzToRgbMatrix : xyz * xyzD50ToD65Matrix * xyzToRgbMatrix;
}

half3 xyzToSrgb(float3 xyz) {
    return linearToSrgb(half3(xyzToLinearRgb(xyz)));
}

float labToXyzNonlinear(float transformed) {
    return transformed > 0.206897f ? transformed * transformed * transformed : 0.12841854934f * (transformed - 0.137931034f);
}

float3 labToXyz(float3 lab) {
    float whiteScaled = (lab.x + 16.0f) / 116.0f;

    return whiteReference * float3(
        labToXyzNonlinear(whiteScaled + lab.y / 500.0f),
        labToXyzNonlinear(whiteScaled),
        labToXyzNonlinear(whiteScaled - lab.z / 200.0f)
    );
}

half3 labToSrgb(float3 lab) {
    return xyzToSrgb(labToXyz(lab));
}

float3 lchToLab(float3 lch) {
    float hueRadians = lch.z * (PI / 180.0f);
    return float3(lch.x, lch.y * cos(hueRadians), lch.y * sin(hueRadians));
}

half3 lchToSrgb(float3 lch) {
    return labToSrgb(lchToLab(lch));
}

half3 hsvToRgb(half3 hsv) {
    half4 k = half4(1.0h, 2.0h / 3.0h, 1.0h / 3.0h, 3.0h);
    half3 p = abs(fract(hsv.xxx + k.xyz) * 6.0h - k.www);
    return hsv.z * mix(k.xxx, clamp(p - k.xxx, 0.0h, 1.0h), hsv.y);
}

float vectorToAngle(float2 vector) {
    float angle = atan2(vector.y, vector.x);
    return (angle < 0.0f) ? angle + 2.0f * PI : angle;
}

half3 vectorToRainbowColor(float2 vector) {
    float angle = vectorToAngle(vector);
    half hue = half(angle / (2.0f * PI));
    half3 hsv = half3(hue, 1.0h, 1.0h);
    return hsvToRgb(hsv);
}

half4 sampleWithDispersion(texture2d<half> texture, float2 baseUv, float2 offset, float dispersionFactor) {
    half4 color = half4(1.0h);
    color.r = texture.sample(textureSampler, baseUv + offset * (1.0f - (refractiveIndexRed - 1.0f) * dispersionFactor)).r;
    color.g = texture.sample(textureSampler, baseUv + offset * (1.0f - (refractiveIndexGreen - 1.0f) * dispersionFactor)).g;
    color.b = texture.sample(textureSampler, baseUv + offset * (1.0f - (refractiveIndexBlue - 1.0f) * dispersionFactor)).b;
    return color;
}

fragment half4 liquidGlassEffect(
    VertexOutput input [[stage_in]],
    constant ShaderUniforms& uniforms [[buffer(0)]],
    texture2d<half> background [[texture(0)]]
) {
    float2 logicalResolution = uniforms.resolution / uniforms.contentsScale;
    float2 fragmentPixelCoord = float2(input.uv) * uniforms.resolution;
    float shapeDistance = primaryShapeSDF(fragmentPixelCoord, uniforms);

    half4 outputColor;

    if (shapeDistance < 0.005f) {
        float normalizedDepth = -shapeDistance * logicalResolution.y;

        float depthRatio = 1.0f - normalizedDepth / uniforms.glassThickness;
        float incidentAngle = asin(pow(depthRatio, 2.0f));
        float transmittedAngle = asin(1.0f / uniforms.refractiveIndex * sin(incidentAngle));
        float edgeShiftFactor = -tan(transmittedAngle - incidentAngle);

        if (normalizedDepth >= uniforms.glassThickness) {
            edgeShiftFactor = 0.0f;
        }

        if (edgeShiftFactor <= 0.0f) {
            outputColor = background.sample(textureSampler, float2(input.uv));
            outputColor = mix(
                outputColor,
                half4(half3(uniforms.materialTint.rgb), 1.0h),
                half(uniforms.materialTint.a * 0.8f)
            );
        } else {
            float2 surfaceNormal = computeSurfaceNormal(fragmentPixelCoord, uniforms);

            half2 offsetUv = half2(
                -surfaceNormal * edgeShiftFactor * 0.05f * uniforms.contentsScale * float2(
                    uniforms.resolution.y / (logicalResolution.x * uniforms.contentsScale),
                    1.0f
                )
            );

            half4 refractedWithDispersion = sampleWithDispersion(
                background,
                float2(input.uv),
                float2(offsetUv),
                uniforms.dispersionStrength
            );

            outputColor = mix(
                refractedWithDispersion,
                half4(half3(uniforms.materialTint.rgb), 1.0h),
                half(uniforms.materialTint.a * 0.8f)
            );

            float fresnelValue = clamp(
                pow(
                    1.0f + shapeDistance * logicalResolution.y / 1500.0f
                    * pow(500.0f / uniforms.fresnelDistanceRange, 2.0f)
                    + uniforms.fresnelEdgeSharpness,
                    5.0f
                ),
                0.0f, 1.0f
            );

            half3 fresnelBaseTint = mix(
                half3(1.0h),
                half3(uniforms.materialTint.rgb),
                half(uniforms.materialTint.a * 0.5f)
            );

            float3 fresnelLch = srgbToLch(fresnelBaseTint);
            fresnelLch.x += 20.0f * fresnelValue * uniforms.fresnelIntensity;
            fresnelLch.x = clamp(fresnelLch.x, 0.0f, 100.0f);

            outputColor = mix(
                outputColor,
                half4(lchToSrgb(fresnelLch), 1.0h),
                half(fresnelValue * uniforms.fresnelIntensity * 0.7f * length(surfaceNormal))
            );

            float glareGeometryValue = clamp(
                pow(
                    1.0f + shapeDistance * logicalResolution.y / 1500.0f
                    * pow(500.0f / uniforms.glareDistanceRange, 2.0f)
                    + uniforms.glareEdgeSharpness,
                    5.0f
                ),
                0.0f, 1.0f
            );

            float glareAngle = (
                vectorToAngle(normalize(surfaceNormal)) - PI / 4.0f
                + uniforms.glareDirectionOffset
            ) * 2.0f;

            int isFarSide = 0;

            if ((glareAngle > PI * (2.0f - 0.5f) && glareAngle < PI * (4.0f - 0.5f))
                || glareAngle < PI * (0.0f - 0.5f)) {
                isFarSide = 1;
            }

            float angularGlare = (0.5f + sin(glareAngle) * 0.5f)
                * (isFarSide == 1 ? 1.2f * uniforms.glareOppositeSideBias : 1.2f)
                * uniforms.glareIntensity;

            angularGlare = clamp(
                pow(angularGlare, 0.1f + uniforms.glareAngleConvergence * 2.0f),
                0.0f, 1.0f
            );

            half3 baseGlare = mix(
                refractedWithDispersion.rgb,
                half3(uniforms.materialTint.rgb),
                half(uniforms.materialTint.a * 0.5f)
            );

            float3 glareLch = srgbToLch(baseGlare);
            glareLch.x += 150.0f * angularGlare * glareGeometryValue;
            glareLch.y += 30.0f * angularGlare * glareGeometryValue;
            glareLch.x = clamp(glareLch.x, 0.0f, 120.0f);

            outputColor = mix(
                outputColor,
                half4(lchToSrgb(glareLch), 1.0h),
                half(angularGlare * glareGeometryValue * length(surfaceNormal))
            );
        }
    } else {
        outputColor = half4(0);
    }

    // Saturation from the tweak settings (1 = unchanged, 0 = grayscale)
    half luma = dot(outputColor.rgb, half3(0.299h, 0.587h, 0.114h));
    outputColor.rgb = mix(half3(luma), outputColor.rgb, half(uniforms.saturation));

    // Boundary anti-aliasing (smoothstep blend)
    outputColor = mix(
        outputColor,
        half4(0),
        smoothstep(-0.01f, 0.005f, shapeDistance)
    );

    return outputColor;
}
