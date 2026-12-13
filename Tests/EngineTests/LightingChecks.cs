using System.Numerics;
using System.Text.Json;
using WolfSlop.Engine.Graphics;
using WolfSlop.Engine.World;

internal static class LightingChecks
{
    public static int Run()
    {
        var assertions = 0;
        void Check(bool condition, string message)
        {
            assertions++;
            if (!condition) throw new Exception(message);
        }
        void Throws<T>(Action action) where T : Exception
        {
            try { action(); }
            catch (T) { assertions++; return; }
            throw new Exception($"Expected {typeof(T).Name}.");
        }

        // Ambient light defaults, indoor overrides, and validation.
        var ambient = new AmbientLight(new(0.7f, 0.8f, 0.9f), 0.5f);
        ambient.Validate();
        Check(ambient.EffectiveIndoorColor == ambient.Color && ambient.EffectiveIndoorIntensity == ambient.Intensity,
            "Ambient light did not fall back to outdoor values when indoor overrides are omitted.");
        var splitAmbient = new AmbientLight(new(0.7f, 0.8f, 0.9f), 0.5f, new(0.3f, 0.25f, 0.2f), 0.2f);
        splitAmbient.Validate();
        Check(splitAmbient.EffectiveIndoorColor == new Vector3(0.3f, 0.25f, 0.2f) && splitAmbient.EffectiveIndoorIntensity == 0.2f,
            "Ambient light lost explicit indoor overrides.");
        Throws<ArgumentException>(() => new AmbientLight(new(-0.1f, 0.5f, 0.5f), 0.5f).Validate());
        Throws<ArgumentException>(() => new AmbientLight(Vector3.One, -0.2f).Validate());
        Throws<ArgumentException>(() => new AmbientLight(Vector3.One, 0.5f, null, float.NaN).Validate());

        // Directional light normalization and validation.
        var sun = new DirectionalLight(new(-1f, 0f, -1f), new(1f, 0.95f, 0.8f), 0.9f, CastShadows: true, SkyVisibleOnly: true);
        sun.Validate();
        Check(MathF.Abs(sun.NormalizedDirection.Length() - 1f) < 1e-5f && sun.NormalizedDirection.Z < 0,
            "Directional light did not normalize its travel direction.");
        Throws<ArgumentException>(() => new DirectionalLight(Vector3.Zero, Vector3.One, 1f).Validate());
        Throws<ArgumentException>(() => new DirectionalLight(new(0, 0, -1), Vector3.One, -1f).Validate());

        // Point, spot, and area light factories + validation.
        var point = Light.Point(new(3f, 4f, 0.6f), new(1f, 0.4f, 0.1f), 2f, 10f, castShadows: true);
        point.Validate();
        Check(point.Kind == LightKind.Point && point.CastShadows && point.BoundingRadius == 10f,
            "Point light factory produced unexpected metadata.");

        var spot = Light.Spot(new(2f, 2f, 2f), new(0f, 1f, -0.5f), Vector3.One, 1.8f, 16f, 15f, 35f, castShadows: true);
        spot.Validate();
        Check(spot.Kind == LightKind.Spot && spot.CastShadows && MathF.Abs(spot.Direction.Length() - 1f) < 1e-5f,
            "Spotlight factory did not normalize direction or preserve shadow flag.");
        Throws<ArgumentException>(() => Light.Spot(Vector3.Zero, new(0, 0, -1), Vector3.One, 1f, 10f, 40f, 20f).Validate());
        Throws<ArgumentException>(() => Light.Spot(Vector3.Zero, new(0, 0, -1), Vector3.One, 1f, 10f, 10f, 95f).Validate());
        Throws<ArgumentException>(() => Light.Spot(Vector3.Zero, new(0, 0, -1), Vector3.One, 1f, 10f, 0f, 0f).Validate());

        var area = Light.Area(new(5f, 5f, 0.95f), new(0f, 0f, -1f), new(4f, 1.5f), new(1f, 0.9f, 0.7f), 1.2f, 12f,
            right: new(1f, 0f, 0.5f), twoSided: true, castShadows: true);
        area.Validate();
        Check(area.Kind == LightKind.Area && area.TwoSided && area.CastShadows &&
              MathF.Abs(Vector3.Dot(area.Direction, area.Right)) < 1e-5f &&
              MathF.Abs(area.Right.Length() - 1f) < 1e-5f &&
              area.BoundingRadius > 12f,
            "Area light factory did not orthonormalize its tangent axis or expand bounding radius.");
        var autoRight = Light.OrthonormalRight(new(0f, 0f, -1f), Vector3.Zero);
        Check(MathF.Abs(Vector3.Dot(new(0f, 0f, -1f), autoRight)) < 1e-5f && MathF.Abs(autoRight.Length() - 1f) < 1e-5f,
            "Area light fallback tangent was not orthonormal to vertical normal.");
        Throws<ArgumentException>(() => Light.Area(Vector3.Zero, new(0, 0, -1), new(0f, 1f), Vector3.One, 1f, 8f).Validate());
        Throws<ArgumentException>(() => Light.Point(Vector3.Zero, Vector3.One, 1f, -2f).Validate());

        // SceneLighting.Unlit compatibility and validation.
        SceneLighting.Unlit.Validate();
        Check(SceneLighting.Unlit.LegacySideShading && SceneLighting.Unlit.SpecularIntensity == 0f &&
              SceneLighting.Unlit.Directional == null && SceneLighting.Unlit.Ambient.Color == Vector3.One,
            "SceneLighting.Unlit did not preserve legacy unlit defaults.");
        var sceneLighting = new SceneLighting(splitAmbient, sun) { SpecularIntensity = 0.3f, SpecularPower = 32f };
        sceneLighting.Validate();
        Throws<ArgumentException>(() => (sceneLighting with { SpecularPower = 0f }).Validate());
        Throws<ArgumentException>(() => (sceneLighting with { SkyBrightness = -0.1f }).Validate());

        // Sprite emissive packing into bits 8..11 without clobbering existing flags or directional angles.
        var atlas = new SpriteAtlas
        {
            Directions = 4,
            Frames = [new() { X = 0, Y = 0, Width = 16, Height = 16 }, new() { X = 16, Y = 0, Width = 16, Height = 16 },
                new() { X = 32, Y = 0, Width = 16, Height = 16 }, new() { X = 48, Y = 0, Width = 16, Height = 16 }]
        };
        var baseSprite = new Sprite(new(2f, 2f), 0, 1) { Atlas = atlas, FacingCamera = false, SwapRedBlue = true, RotationDegrees = 90f };
        var litSprite = baseSprite with { Emissive = 1f };
        var baseKind = baseSprite.ViewKind(1);
        var litKind = litSprite.ViewKind(1);
        Check(((baseKind >> 8) & 15u) == 0u && ((litKind >> 8) & 15u) == 15u &&
              (litKind & 0xFFFF00FFu) == (baseKind & 0xFFFF00FFu),
            "Sprite emissive packing interfered with existing sprite kind flags or directional normal angle.");
        var panel = new Sprite(Vector2.Zero, 0, 0) { Kind = SpriteKind.DirectionalPlane, RotationDegrees = -45f };
        var panelKind = panel.ViewKind(Vector2.UnitX);
        Check(panelKind == (57344u << 16 | (uint)(SpriteKind.FixedPlane | SpriteKind.DirectionalPlane)) &&
              panelKind == panel.ViewKind(Vector2.UnitY), "A standalone rotated panel needs a fixed world normal from any view.");

        // MapCompiler JSON compilation of lighting, static lights (point/spot/area), and emissive sprites.
        var objects = new Dictionary<int, MapObjectDefinition>
        {
            [0] = new PassageDefinition { Id = 0, RaycastTransparent = true, Collides = false, FloorTexture = "f.png", CeilingMode = "sky" },
            [1] = new WallDefinition { Id = 1, RaycastTransparent = false, Collides = true, PassageId = 0, Textures = new() { North = "w.png", East = "w.png", South = "w.png", West = "w.png" } },
            [2] = new SpriteDefinition { Id = 2, RaycastTransparent = true, Collides = false, PassageId = 0, Texture = "s.png", TextureLayer = 0, Emissive = 0.8f }
        };
        var compiler = new MapCompiler(objects, 16, 16);
        var json = """
        {
          "sky": { "texture": "sky.jpg" },
          "lighting": {
            "ambient": { "color": { "r": 0.6, "g": 0.7, "b": 0.8 }, "intensity": 0.45, "indoorIntensity": 0.2 },
            "directional": { "direction": { "x": -0.5, "y": 0.2, "z": -0.8 }, "color": { "r": 1, "g": 0.9, "b": 0.8 }, "intensity": 0.9 },
            "specularIntensity": 0.25,
            "specularPower": 24
          },
          "lights": [
            { "kind": "point", "position": { "x": 1.5, "y": 1.5, "z": 0.7 }, "intensity": 1.5, "range": 6 },
            { "kind": "spot", "position": { "x": 2.5, "y": 1.5, "z": 2.0 }, "direction": { "x": 0, "y": 0, "z": -1 }, "innerConeDegrees": 20, "outerConeDegrees": 45, "range": 9 },
            { "kind": "area", "position": { "x": 1.5, "y": 2.5, "z": 0.95 }, "direction": { "x": 0, "y": 0, "z": -1 }, "width": 2.5, "height": 1.0, "twoSided": true, "range": 8 }
          ],
          "worldMap": [
            [1, 1, 1, 1],
            [1, 0, 2, 1],
            [1, 0, 0, 1],
            [1, 1, 1, 1]
          ]
        }
        """;
        var definition = JsonSerializer.Deserialize<MapDefinition>(json, new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        var compiled = compiler.Compile(definition, 1).Renderer;
        Check(compiled.Lighting is { Directional: not null } && compiled.Lighting.Value.Ambient.EffectiveIndoorIntensity == 0.2f,
            "MapCompiler did not compile JSON scene lighting.");
        Check(compiled.Lights.Count == 3 && compiled.Lights[0].Kind == LightKind.Point &&
              compiled.Lights[1].Kind == LightKind.Spot && compiled.Lights[2].Kind == LightKind.Area &&
              compiled.Lights[2].TwoSided,
            "MapCompiler did not compile point, spot, and area map lights.");
        Check(compiled.Sprites.Count == 1 && MathF.Abs(compiled.Sprites[0].Emissive - 0.8f) < 1e-5f,
            "MapCompiler did not propagate SpriteDefinition.Emissive.");

        var badObjects = new Dictionary<int, MapObjectDefinition>(objects)
        {
            [3] = new SpriteDefinition { Id = 3, RaycastTransparent = true, Collides = false, PassageId = 0, Texture = "s.png", TextureLayer = 1, Emissive = 1.5f }
        };
        Throws<InvalidDataException>(() => new MapCompiler(badObjects, 16, 16));

        Console.WriteLine($"PASS: {assertions} lighting assertions (ambient, directional, point, spot, area, emissive, and map compilation).");
        return assertions;
    }
}
