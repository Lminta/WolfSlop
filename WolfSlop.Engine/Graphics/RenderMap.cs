using System.Numerics;
using WolfSlop.Engine.World;

namespace WolfSlop.Engine.Graphics;

[Flags]
public enum RenderCellFlags : uint
{
    None = 0,
    StopsRay = 1,
    Wall = 2,
    SkyCeiling = 4,
    Door = 8,
    DoorNormalX = 16
}

// All GPU records contain four 32-bit values, matching the native shader structures.
public readonly record struct RenderCell(
    uint MaterialIndex, uint FloorTextureLayer, uint CeilingTextureLayer, RenderCellFlags Flags);

/// <summary>Optional solid architectural mass above the unit-height ground layer (z &gt;= 1).</summary>
/// <remarks>
/// Active when <see cref="TopZ"/> exceeds <see cref="BottomZ"/> and 1.0.
/// A positive <see cref="VerticalTileScale"/> repeats the wall texture vertically every N blocks;
/// a nonpositive value stretches the texture once across [BottomZ, TopZ].
/// </remarks>
public readonly record struct UpperCell(
    float BottomZ, float TopZ, uint MaterialIndex, float VerticalTileScale)
{
    public bool IsActive => TopZ > BottomZ && TopZ > 1f;
}

public readonly record struct WallMaterial(uint North, uint East, uint South, uint West);

public sealed class TextureCatalog
{
    public const uint MissingLayer = uint.MaxValue;
    public const int TextureSize = 64;
    public const uint MaxLayers = 384;
    public IReadOnlyDictionary<uint, string?> Layers { get; }
    public uint LayerCount { get; }
    public IReadOnlyDictionary<uint, AtlasFrame> Frames { get; }

    public TextureCatalog(Dictionary<uint, string?> layers, Dictionary<uint, AtlasFrame>? frames = null)
    {
        if (layers.Keys.Any(layer => layer >= MaxLayers) || frames?.Keys.Any(layer => !layers.ContainsKey(layer)) == true)
            throw new ArgumentException("Texture slots must fit within the catalog; frames need a matching texture layer.");
        Layers = new System.Collections.ObjectModel.ReadOnlyDictionary<uint, string?>(new Dictionary<uint, string?>(layers));
        Frames = new System.Collections.ObjectModel.ReadOnlyDictionary<uint, AtlasFrame>(new Dictionary<uint, AtlasFrame>(frames ?? []));
        LayerCount = layers.Count == 0 ? 1 : checked(layers.Keys.Max() + 1);
    }
}

public sealed record RenderMap(
    int Width,
    int Height,
    IReadOnlyList<RenderCell> Cells,
    IReadOnlyList<WallMaterial> Materials,
    IReadOnlyList<Sprite> Sprites,
    TextureCatalog Textures,
    ulong Revision)
{
    public SkyDefinition? Sky { get; init; }
    public Vector3? FogColor { get; init; }
    public SceneLighting? Lighting { get; init; }
    public IReadOnlyList<Light> Lights { get; init; } = [];
    // Optional per-cell upper architecture (Length == Width * Height when present).
    public IReadOnlyList<UpperCell> UpperCells { get; init; } = [];
    // Road center X and cross-road half-width at each integer Y, including the far edge.
    public IReadOnlyList<Vector2> RoadMarkings { get; init; } = [];
    public float RoadLaneWidth { get; init; } = 4;
    // Optional second road at a junction, with zero half-width for rows without a ramp.
    public IReadOnlyList<Vector2> RampMarkings { get; init; } = [];
    public IReadOnlyList<Vector2> OpposingRoadMarkings { get; init; } = [];
    public IReadOnlyList<Vector2> OpposingRampMarkings { get; init; } = [];
    public IReadOnlyDictionary<string, System.Text.Json.JsonElement> Metadata { get; init; } = new Dictionary<string, System.Text.Json.JsonElement>();

    public bool IsCellCovered(int x, int y)
    {
        if (x < 0 || y < 0 || x >= Width || y >= Height) return false;
        var index = y * Width + x;
        if (!Cells[index].Flags.HasFlag(RenderCellFlags.SkyCeiling)) return true;
        return UpperCells.Count == Cells.Count && UpperCells[index].IsActive;
    }
}
