using System.Numerics;

namespace WolfSlop.Engine.Graphics;

public enum LightKind : uint
{
    Point = 0,
    Spot = 1,
    Area = 2
}

[Flags]
public enum LightFlags : uint
{
    None = 0,
    CastShadows = 1,
    TwoSided = 2
}

/// <summary>Base fill illumination that remains visible in shadow, with optional under-roof override.</summary>
public readonly record struct AmbientLight(
    Vector3 Color,
    float Intensity = 1f,
    Vector3? IndoorColor = null,
    float? IndoorIntensity = null)
{
    public Vector3 EffectiveIndoorColor => IndoorColor ?? Color;
    public float EffectiveIndoorIntensity => IndoorIntensity ?? Intensity;

    public void Validate()
    {
        LightValidation.Color(Color, "Ambient color");
        LightValidation.NonNegative(Intensity, "Ambient intensity");
        if (IndoorColor is { } indoor) LightValidation.Color(indoor, "Indoor ambient color");
        if (IndoorIntensity is { } indoorIntensity) LightValidation.NonNegative(indoorIntensity, "Indoor ambient intensity");
    }
}

/// <summary>Infinite directional light (sun or moon). Direction is the travel direction of light rays.</summary>
public readonly record struct DirectionalLight(
    Vector3 Direction,
    Vector3 Color,
    float Intensity = 1f,
    bool CastShadows = true,
    bool SkyVisibleOnly = true)
{
    public Vector3 NormalizedDirection => LightValidation.NormalizeOrDefault(Direction, new(0f, 0f, -1f));

    public void Validate()
    {
        LightValidation.Direction(Direction, "Directional light direction");
        LightValidation.Color(Color, "Directional light color");
        LightValidation.NonNegative(Intensity, "Directional light intensity");
    }
}

/// <summary>Local 3D world light: point, spotlight cone, or rectangular oriented area light.</summary>
public readonly record struct Light
{
    public LightKind Kind { get; init; }
    public Vector3 Position { get; init; }
    public Vector3 Color { get; init; }
    public float Intensity { get; init; }
    public float Range { get; init; }
    /// <summary>Softening radius in world blocks controlling inverse-square falloff near the source.</summary>
    public float FalloffRadius { get; init; }
    /// <summary>Unit travel direction for spotlights, or emitting surface normal for area lights.</summary>
    public Vector3 Direction { get; init; }
    /// <summary>Half-angle in degrees of the full-brightness spotlight inner cone.</summary>
    public float InnerConeDegrees { get; init; }
    /// <summary>Half-angle in degrees where the spotlight cone fades to zero.</summary>
    public float OuterConeDegrees { get; init; }
    /// <summary>Optional horizontal tangent axis for rectangular area lights.</summary>
    public Vector3 Right { get; init; }
    /// <summary>Full width and height in world blocks for rectangular area lights.</summary>
    public Vector2 Size { get; init; }
    public LightFlags Flags { get; init; }

    public bool CastShadows => Flags.HasFlag(LightFlags.CastShadows);
    public bool TwoSided => Flags.HasFlag(LightFlags.TwoSided);

    /// <summary>Maximum horizontal reach in world blocks for culling.</summary>
    public float BoundingRadius => Range + (Kind == LightKind.Area ? Size.Length() * 0.5f : 0f);

    public static Light Point(Vector3 position, Vector3 color, float intensity, float range,
        bool castShadows = false, float falloffRadius = 0.75f) => new()
    {
        Kind = LightKind.Point,
        Position = position,
        Color = color,
        Intensity = intensity,
        Range = range,
        FalloffRadius = falloffRadius,
        Flags = castShadows ? LightFlags.CastShadows : LightFlags.None
    };

    public static Light Spot(Vector3 position, Vector3 direction, Vector3 color, float intensity, float range,
        float innerConeDegrees, float outerConeDegrees, bool castShadows = false, float falloffRadius = 1.25f) => new()
    {
        Kind = LightKind.Spot,
        Position = position,
        Direction = LightValidation.NormalizeOrDefault(direction, new(0f, 0f, -1f)),
        Color = color,
        Intensity = intensity,
        Range = range,
        FalloffRadius = falloffRadius,
        InnerConeDegrees = innerConeDegrees,
        OuterConeDegrees = outerConeDegrees,
        Flags = castShadows ? LightFlags.CastShadows : LightFlags.None
    };

    public static Light Area(Vector3 position, Vector3 normal, Vector2 size, Vector3 color, float intensity, float range,
        Vector3? right = null, bool twoSided = false, bool castShadows = false, float falloffRadius = 1.0f)
    {
        var unitNormal = LightValidation.NormalizeOrDefault(normal, new(0f, 0f, -1f));
        var unitRight = OrthonormalRight(unitNormal, right ?? Vector3.Zero);
        var flags = (castShadows ? LightFlags.CastShadows : LightFlags.None) |
            (twoSided ? LightFlags.TwoSided : LightFlags.None);
        return new()
        {
            Kind = LightKind.Area,
            Position = position,
            Direction = unitNormal,
            Right = unitRight,
            Size = size,
            Color = color,
            Intensity = intensity,
            Range = range,
            FalloffRadius = falloffRadius,
            Flags = flags
        };
    }

    public static Vector3 OrthonormalRight(Vector3 normal, Vector3 preferredRight)
    {
        var unitNormal = LightValidation.NormalizeOrDefault(normal, new(0f, 0f, -1f));
        var tangent = preferredRight - unitNormal * Vector3.Dot(preferredRight, unitNormal);
        if (tangent.LengthSquared() < 1e-6f)
        {
            var fallback = MathF.Abs(unitNormal.Z) < 0.9f ? Vector3.UnitZ : Vector3.UnitX;
            tangent = Vector3.Cross(fallback, unitNormal);
        }
        return Vector3.Normalize(tangent);
    }

    public void Validate()
    {
        LightValidation.Vector(Position, "Light position");
        LightValidation.Color(Color, "Light color");
        LightValidation.NonNegative(Intensity, "Light intensity");
        LightValidation.NonNegative(Range, "Light range");
        LightValidation.Positive(FalloffRadius <= 0 ? 1f : FalloffRadius, "Light falloffRadius");
        if (FalloffRadius < 0 || !float.IsFinite(FalloffRadius))
            throw new ArgumentException("Light falloffRadius must be finite and nonnegative.");
        switch (Kind)
        {
            case LightKind.Point:
                break;
            case LightKind.Spot:
                LightValidation.Direction(Direction, "Spotlight direction");
                if (!float.IsFinite(InnerConeDegrees) || !float.IsFinite(OuterConeDegrees) ||
                    InnerConeDegrees < 0 || OuterConeDegrees <= 0 || InnerConeDegrees > OuterConeDegrees || OuterConeDegrees > 90)
                    throw new ArgumentException("Spotlight cone angles must satisfy 0 <= innerConeDegrees <= outerConeDegrees <= 90.");
                break;
            case LightKind.Area:
                LightValidation.Direction(Direction, "Area light normal");
                if (!float.IsFinite(Size.X) || !float.IsFinite(Size.Y) || Size.X <= 0 || Size.Y <= 0)
                    throw new ArgumentException("Area light size must have positive finite width and height.");
                break;
            default:
                throw new ArgumentException($"Unsupported light kind '{Kind}'.");
        }
    }
}

/// <summary>Global scene lighting environment: ambient, optional directional sun/moon, specular, and sky tint.</summary>
public readonly record struct SceneLighting(
    AmbientLight Ambient,
    DirectionalLight? Directional = null)
{
    public static SceneLighting Unlit { get; } = new(new AmbientLight(Vector3.One, 1f), null)
    {
        LegacySideShading = true,
        SpecularIntensity = 0f
    };

    public bool LegacySideShading { get; init; }
    public float SpecularIntensity { get; init; } = 0.28f;
    public float SpecularPower { get; init; } = 32f;
    public Vector3 SkyTint { get; init; } = Vector3.One;
    public float SkyBrightness { get; init; } = 1f;

    public void Validate()
    {
        Ambient.Validate();
        Directional?.Validate();
        LightValidation.NonNegative(SpecularIntensity, "Specular intensity");
        LightValidation.Positive(SpecularPower, "Specular power");
        LightValidation.Color(SkyTint, "Sky tint");
        LightValidation.NonNegative(SkyBrightness, "Sky brightness");
    }
}

internal static class LightValidation
{
    public static void Vector(Vector3 value, string name)
    {
        if (!float.IsFinite(value.X) || !float.IsFinite(value.Y) || !float.IsFinite(value.Z))
            throw new ArgumentException($"{name} must be finite.");
    }

    public static void Color(Vector3 value, string name)
    {
        Vector(value, name);
        if (value.X < 0 || value.Y < 0 || value.Z < 0)
            throw new ArgumentException($"{name} components must be nonnegative.");
    }

    public static void Direction(Vector3 value, string name)
    {
        Vector(value, name);
        if (value.LengthSquared() < 1e-8f)
            throw new ArgumentException($"{name} must be nonzero.");
    }

    public static void NonNegative(float value, string name)
    {
        if (!float.IsFinite(value) || value < 0)
            throw new ArgumentException($"{name} must be finite and nonnegative.");
    }

    public static void Positive(float value, string name)
    {
        if (!float.IsFinite(value) || value <= 0)
            throw new ArgumentException($"{name} must be finite and positive.");
    }

    public static Vector3 NormalizeOrDefault(Vector3 value, Vector3 fallback) =>
        value.LengthSquared() >= 1e-8f ? Vector3.Normalize(value) : fallback;
}
