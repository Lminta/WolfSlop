using WolfSlop.Engine.Graphics;

internal static class UpperStructureChecks
{
    public static int Run()
    {
        var assertions = 0;
        void Check(bool condition, string message)
        {
            assertions++;
            if (!condition) throw new Exception(message);
        }
        void Reject(Action action, string message)
        {
            try { action(); }
            catch (InvalidDataException) { assertions++; return; }
            throw new Exception(message);
        }

        Check(!default(UpperCell).IsActive, "Default UpperCell must not be active.");
        Check(!new UpperCell(1f, 1f, 0, 1f).IsActive, "Zero-thickness UpperCell must not be active.");
        Check(new UpperCell(1.4f, 2.8f, 3, 0f).IsActive, "Elevated UpperCell above z=1 must be active.");

        var grid = Enumerable.Range(0, 7).Select(x => Enumerable.Range(0, 7)
            .Select(y => x == 0 || y == 0 || x == 6 || y == 6 ? 1 : (x == 3 && y == 3 ? 2 : (x == 4 && y == 3 ? 3 : 0)))
            .ToArray()).ToArray();
        var definition = new MapDefinition
        {
            WorldMap = grid,
            Sky = new() { Texture = "textures/sky.png" },
            Spawn = new() { X = 2.5f, Y = 2.5f, DirectionX = 1, DirectionY = 0, MoveSpeed = 5, RotSpeed = 2 }
        };
        var objects = new Dictionary<int, MapObjectDefinition>
        {
            [0] = new PassageDefinition
            {
                Id = 0,
                RaycastTransparent = true,
                Collides = false,
                CeilingMode = "sky",
                FloorTexture = "textures/floor.png"
            },
            [1] = new WallDefinition
            {
                Id = 1,
                PassageId = 0,
                RaycastTransparent = false,
                Collides = true,
                Textures = new WallTextures { North = "textures/wall.png", East = "textures/wall.png", South = "textures/wall.png", West = "textures/wall.png" },
                Upper = new UpperStructureDefinition
                {
                    BottomZ = 1f,
                    TopZ = 4.5f,
                    VerticalTileScale = 1.5f,
                    Textures = new WallTextures { North = "textures/upper-wall.png", East = "textures/upper-wall.png", South = "textures/upper-wall.png", West = "textures/upper-wall.png" }
                }
            },
            [2] = new PassageDefinition
            {
                Id = 2,
                RaycastTransparent = true,
                Collides = false,
                CeilingMode = "sky",
                FloorTexture = "textures/floor.png",
                CeilingTexture = "textures/soffit.png",
                Upper = new UpperStructureDefinition
                {
                    BottomZ = 1.45f,
                    TopZ = 2.85f,
                    VerticalTileScale = 0f,
                    Textures = new WallTextures { North = "textures/bridge.png", East = "textures/bridge.png", South = "textures/bridge.png", West = "textures/bridge.png" }
                }
            },
            [3] = new PassageDefinition
            {
                Id = 3,
                RaycastTransparent = true,
                Collides = false,
                CeilingMode = "texture",
                FloorTexture = "textures/floor.png",
                CeilingTexture = "textures/tunnel.png"
            },
            [4] = new WallDefinition
            {
                Id = 4,
                PassageId = 0,
                RaycastTransparent = false,
                Collides = true,
                Textures = new WallTextures { North = "textures/unused.png", East = "textures/unused.png", South = "textures/unused.png", West = "textures/unused.png" }
            }
        };

        Reject(() => new TileMap(definition, new Dictionary<int, MapObjectDefinition>(objects)
        {
            [2] = ((PassageDefinition)objects[2]) with { Upper = new UpperStructureDefinition { BottomZ = 0.5f, TopZ = 2f } }
        }, 32, 32), "UpperStructureDefinition must reject BottomZ below 1.");
        Reject(() => new TileMap(definition, new Dictionary<int, MapObjectDefinition>(objects)
        {
            [2] = ((PassageDefinition)objects[2]) with { Upper = new UpperStructureDefinition { BottomZ = 2f, TopZ = 2f } }
        }, 32, 32), "UpperStructureDefinition must reject TopZ <= BottomZ.");
        Reject(() => new TileMap(definition, new Dictionary<int, MapObjectDefinition>(objects)
        {
            [2] = ((PassageDefinition)objects[2]) with { Upper = new UpperStructureDefinition { BottomZ = 1f, TopZ = 3f, VerticalTileScale = float.NaN } }
        }, 32, 32), "UpperStructureDefinition must reject non-finite VerticalTileScale.");

        var tileMap = new TileMap(definition, objects, 32, 32);
        var renderMap = tileMap.RendererMap;
        Check(renderMap.UpperCells.Count == renderMap.Width * renderMap.Height,
            "Compiled RenderMap must populate UpperCells for every cell.");

        var openIdx = 2 * renderMap.Width + 2;
        var bridgeIdx = 3 * renderMap.Width + 3;
        var tunnelIdx = 3 * renderMap.Width + 4;
        var wallIdx = 0;

        Check(!renderMap.UpperCells[openIdx].IsActive && !renderMap.IsCellCovered(2, 2),
            "Open sky cell must not have an active UpperCell or report covered.");

        var bridgeUpper = renderMap.UpperCells[bridgeIdx];
        Check(bridgeUpper.IsActive && MathF.Abs(bridgeUpper.BottomZ - 1.45f) < 1e-4f &&
              MathF.Abs(bridgeUpper.TopZ - 2.85f) < 1e-4f && bridgeUpper.VerticalTileScale == 0f,
            "Elevated bridge passage did not compile its UpperCell bounds and tile scale.");
        Check(renderMap.Cells[bridgeIdx].Flags.HasFlag(RenderCellFlags.SkyCeiling) &&
              renderMap.Cells[bridgeIdx].CeilingTextureLayer != TextureCatalog.MissingLayer,
            "Elevated sky-mode passage must keep SkyCeiling flag while compiling its soffit CeilingTextureLayer.");
        Check(renderMap.IsCellCovered(3, 3), "Elevated underpass cell must report IsCellCovered = true.");
        Check(renderMap.IsCellCovered(4, 3), "Solid z=1 tunnel cell must report IsCellCovered = true.");

        var wallUpper = renderMap.UpperCells[wallIdx];
        Check(wallUpper.IsActive && MathF.Abs(wallUpper.TopZ - 4.5f) < 1e-4f &&
              MathF.Abs(wallUpper.VerticalTileScale - 1.5f) < 1e-4f,
            "Wall UpperStructureDefinition did not compile into UpperCells.");

        Check(renderMap.Textures.Layers.Values.Contains("textures/bridge.png") &&
              renderMap.Textures.Layers.Values.Contains("textures/soffit.png") &&
              renderMap.Textures.Layers.Values.Contains("textures/upper-wall.png"),
            "Upper structure textures and elevated soffit textures must be included in used RenderMap.Textures.");
        Check(tileMap.FullTextures.Layers.Values.Contains("textures/unused.png"),
            "TileMap.FullTextures must retain palette materials not placed in the initial grid.");
        Check(tileMap.GetMaterialIndex(4) < (uint)renderMap.Materials.Count,
            "TileMap.GetMaterialIndex must return a valid material index for palette wall definitions.");

        return assertions;
    }
}
