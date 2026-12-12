using System.Diagnostics;
using System.Numerics;
using System.Runtime.InteropServices;
using SDL3;
using SkiaSharp;
using WolfSlop.Engine.Assets;
using WolfSlop.Engine.Graphics;
using WolfSlop.Engine.World;

namespace WolfSlop.Engine.Sdl.Graphics;

/// <summary>SDL GPU raycasting, textured surfaces, and ordered sprite rendering.</summary>
public sealed unsafe class SdlSceneRenderer : ISceneRenderer, IDisposable
{
    private readonly GpuDevice _gpu;
    private readonly IAssetSource _assets;
    private readonly RendererSettings _settings;
    private readonly List<nint> _pipelines = [], _shaders = [], _samplers = [];
    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private readonly List<SKBitmap> _overlays = [];
    private readonly Dictionary<string, nint> _skyTextures = new(StringComparer.Ordinal);
    private SKBitmap? _composite;
    private const int MaxGpuLights = 64;
    private nint _compute, _walls, _sprites, _uiPipeline;
    private nint _cells, _upperCells, _materials, _roadMarkings, _spriteBuffer, _lightBuffer, _rays, _textures, _world, _presentation, _uiTexture;
    private nint _clamp, _repeat, _skySampler;
    private uint _layers;
    private int _spriteCapacity, _lightCapacity;
    private float _maxUpperHeight = 1f;
    private RenderMap? _uploadedMap;
    private RenderFrame _frame;
    private int _phase;
    private bool _fresh = true;
    private int _width, _height, _uiWidth, _uiHeight;
    public string Driver => SDL.GetGPUDeviceDriver(_gpu.Handle) ?? "unknown";

    public SdlSceneRenderer(GpuDevice gpu, IAssetSource assets, RendererSettings settings)
    {
        _gpu = gpu; _assets = assets; _settings = settings;
        _compute = gpu.Compute("raycast");
        nint Shader(string file, string entry, SDL.GPUShaderStage stage, uint samplers, uint buffers, uint uniforms)
        { var shader = gpu.Shader(file, entry, stage, samplers, buffers, uniforms); _shaders.Add(shader); return shader; }
        var fullscreen = Shader("fullscreen", "main", SDL.GPUShaderStage.Vertex, 0, 0, 0);
        _walls = gpu.Pipeline(fullscreen, Shader("walls", "main", SDL.GPUShaderStage.Fragment, 3, 6, 4), SDL.GPUTextureFormat.R8G8B8A8Unorm);
        _sprites = gpu.Pipeline(Shader("sprites-vertex", "vertexMain", SDL.GPUShaderStage.Vertex, 0, 1, 1),
            Shader("sprites-fragment", "fragmentMain", SDL.GPUShaderStage.Fragment, 1, 4, 4), SDL.GPUTextureFormat.R8G8B8A8Unorm, true);
        _uiPipeline = gpu.Pipeline(fullscreen, Shader("ui", "main", SDL.GPUShaderStage.Fragment, 1, 0, 1), SDL.GPUTextureFormat.R8G8B8A8Unorm, true);
        _pipelines.AddRange([_walls, _sprites, _uiPipeline]);
        UpdateFiltering();
        Resize();
    }

    private void UpdateFiltering()
    {
        foreach (var sampler in _samplers) SDL.ReleaseGPUSampler(_gpu.Handle, sampler);
        _samplers.Clear();
        nint Create(SDL.GPUSamplerAddressMode u, SDL.GPUSamplerAddressMode v)
        {
            var sampler = GpuDevice.Require(SDL.CreateGPUSampler(_gpu.Handle, new() {
                MinFilter = SDL.GPUFilter.Linear, MagFilter = SDL.GPUFilter.Linear, MipmapMode = SDL.GPUSamplerMipmapMode.Linear,
                AddressModeU = u, AddressModeV = v, AddressModeW = SDL.GPUSamplerAddressMode.ClampToEdge,
                EnableAnisotropy = _settings.MaxAnisotropy > 1, MaxAnisotropy = _settings.MaxAnisotropy, MaxLod = 20 }));
            _samplers.Add(sampler); return sampler;
        }
        _clamp = Create(SDL.GPUSamplerAddressMode.ClampToEdge, SDL.GPUSamplerAddressMode.ClampToEdge);
        _repeat = Create(SDL.GPUSamplerAddressMode.Repeat, SDL.GPUSamplerAddressMode.Repeat);
        _skySampler = Create(SDL.GPUSamplerAddressMode.Repeat, SDL.GPUSamplerAddressMode.ClampToEdge);
    }

    public void ApplySettings(RendererSettings settings)
    {
        settings.Validate();
        SDL.WaitForGPUIdle(_gpu.Handle);
        _settings.Apply(settings); UpdateFiltering(); Resize(); _fresh = true;
    }

    private void Resize()
    {
        if (_width == _settings.Width && _height == _settings.Height) return;
        ReleaseTexture(ref _world); ReleaseTexture(ref _presentation); ReleaseBuffer(ref _rays);
        _width = _settings.Width; _height = _settings.Height;
        _world = _gpu.Texture((uint)_width, (uint)_height, target: true);
        _presentation = _gpu.Texture((uint)_width, (uint)_height, target: true);
        _rays = _gpu.Buffer((uint)_width * 16, SDL.GPUBufferUsageFlags.ComputeStorageWrite | SDL.GPUBufferUsageFlags.GraphicsStorageRead);
        _fresh = true;
    }

    public Task PrepareSceneAsync(RenderMap map, CancellationToken cancellationToken = default,
        Func<string, Task>? reportProgress = null, SceneResources? resources = null)
    {
        ReleaseScene();
        var command = GpuDevice.Require(SDL.AcquireGPUCommandBuffer(_gpu.Handle));
        try
        {
            foreach (var path in resources?.OverlayTextures ?? [])
            { cancellationToken.ThrowIfCancellationRequested(); _overlays.Add(Decode(path)); }
            var catalog = resources?.Textures ?? map.Textures;
            _layers = catalog.LayerCount;
            var images = new Dictionary<string, SKBitmap>();
            try
            {
                foreach (var path in catalog.Layers.Values.Where(p => p != null).Distinct())
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    images[path!] = AssetImage.Decode(_assets, path!);
                }
                var largest = catalog.Layers.Max(pair => pair.Value == null ? 64 : catalog.Frames.TryGetValue(pair.Key, out var crop)
                    ? Math.Max(crop.Width, crop.Height) : Math.Max(images[pair.Value].Width, images[pair.Value].Height));
                var limit = (int)Math.Sqrt(128 * 1024 * 1024 / (4.0 * _layers * 4 / 3));
                var size = 1; while (size * 2 <= Math.Min(2048, limit) && size < largest) size *= 2;
                var levels = (uint)BitOperations.Log2((uint)size) + 1;
                _textures = _gpu.Texture((uint)size, (uint)size, Math.Max(2, _layers), levels);
                for (uint layer = 0; layer < Math.Max(2, _layers); layer++)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    using var bitmap = new SKBitmap(new SKImageInfo(size, size, SKColorType.Rgba8888, SKAlphaType.Premul));
                    using (var canvas = new SKCanvas(bitmap))
                    {
                        canvas.Clear(SKColors.Magenta);
                        if (catalog.Layers.TryGetValue(layer, out var path) && path != null)
                        {
                            var image = images[path];
                            var source = catalog.Frames.TryGetValue(layer, out var crop)
                                ? new SKRect(crop.X, crop.Y, crop.X + crop.Width, crop.Y + crop.Height) : new SKRect(0, 0, image.Width, image.Height);
                            canvas.Clear(SKColors.Transparent);
                            canvas.DrawBitmap(image, source, new SKRect(0, 0, size, size));
                        }
                    }
                    UploadMips(command, _textures, bitmap, layer, levels);
                }
            }
            finally { foreach (var image in images.Values) image.Dispose(); }
            LoadSky(command, map.Sky?.Texture);
            foreach (var path in resources?.SkyTextures ?? [])
            {
                cancellationToken.ThrowIfCancellationRequested();
                LoadSky(command, path);
            }
            _cells = _gpu.Buffer((uint)map.Cells.Count * 16, SDL.GPUBufferUsageFlags.ComputeStorageRead | SDL.GPUBufferUsageFlags.GraphicsStorageRead);
            _upperCells = _gpu.Buffer((uint)Math.Max(1, map.Cells.Count) * 16, SDL.GPUBufferUsageFlags.GraphicsStorageRead);
            _materials = _gpu.Buffer((uint)map.Materials.Count * 16, SDL.GPUBufferUsageFlags.GraphicsStorageRead);
            _roadMarkings = _gpu.Buffer(checked(((uint)map.Height + 1) * 32), SDL.GPUBufferUsageFlags.GraphicsStorageRead);
            _gpu.Upload(command, _materials, MemoryMarshal.AsBytes(map.Materials.ToArray().AsSpan()));
            UploadMap(command, map);
            GpuDevice.Check(SDL.SubmitGPUCommandBuffer(command)); command = 0;
            _clock.Restart(); _fresh = true;
            Console.WriteLine($"[GPU] Prepared {map.Width}x{map.Height}, {map.Sprites.Count} sprites, {_layers} texture layers");
            return Task.CompletedTask;
        }
        catch { if (command != 0) { SDL.CancelGPUCommandBuffer(command); command = 0; } ReleaseScene(); throw; }
        finally { if (command != 0) SDL.CancelGPUCommandBuffer(command); }
    }

    private SKBitmap Decode(string path) => AssetImage.Decode(_assets, path);

    private nint LoadSky(nint command, string? path)
    {
        var key = path ?? string.Empty;
        if (_skyTextures.TryGetValue(key, out var cached)) return cached;
        using var bitmap = path == null ? new SKBitmap(1, 1, SKColorType.Rgba8888, SKAlphaType.Premul) : Decode(path);
        var texture = _gpu.Texture((uint)bitmap.Width, (uint)bitmap.Height);
        try
        {
            _gpu.UploadTexture(command, texture, bitmap.GetPixels(), (uint)bitmap.Width, (uint)bitmap.Height);
            _skyTextures.Add(key, texture);
            return texture;
        }
        catch
        {
            ReleaseTexture(ref texture);
            throw;
        }
    }

    private void UploadMips(nint command, nint texture, SKBitmap bitmap, uint layer, uint levels)
    {
        _gpu.UploadTexture(command, texture, bitmap.GetPixels(), (uint)bitmap.Width, (uint)bitmap.Height, layer);
        for (uint level = 1; level < levels; level++)
        {
            using var mip = bitmap.Resize(new SKImageInfo(Math.Max(1, bitmap.Width >> (int)level), Math.Max(1, bitmap.Height >> (int)level), SKColorType.Rgba8888, SKAlphaType.Premul), new SKSamplingOptions(SKFilterMode.Linear, SKMipmapMode.Linear));
            _gpu.UploadTexture(command, texture, mip.GetPixels(), (uint)mip.Width, (uint)mip.Height, layer, level);
        }
    }
    private void UploadMap(nint command, RenderMap map)
    {
        if (ReferenceEquals(_uploadedMap, map)) return;
        if (map.RoadMarkings.Count > 0)
        {
            if (map.RoadMarkings.Count != map.Height + 1)
                throw new InvalidDataException("Road markings need a sample at every row edge.");
            var rows = map.RoadMarkings.Count;
            var markings = new Vector2[4 * rows];
            CopyBand(map.RoadMarkings, 0);
            CopyBand(map.RampMarkings, 1);
            CopyBand(map.OpposingRoadMarkings, 2);
            CopyBand(map.OpposingRampMarkings, 3);

            void CopyBand(IReadOnlyList<Vector2> band, int index)
            {
                if (band.Count == 0) return;
                if (band.Count != rows)
                    throw new InvalidDataException("Each road marking band needs a sample at every row edge.");
                for (var row = 0; row < rows; row++) markings[index * rows + row] = band[row];
            }
            _gpu.Upload(command, _roadMarkings, MemoryMarshal.AsBytes(markings.AsSpan()));
        }
        _gpu.Upload(command, _cells, MemoryMarshal.AsBytes(map.Cells.ToArray().AsSpan()));
        if (map.UpperCells.Count > 0)
        {
            if (map.UpperCells.Count != map.Cells.Count)
                throw new InvalidDataException("UpperCells must match Cells length.");
            var upper = map.UpperCells.ToArray();
            var maxTop = 1f;
            for (var i = 0; i < upper.Length; i++)
                if (upper[i].IsActive && upper[i].TopZ > maxTop) maxTop = upper[i].TopZ;
            _maxUpperHeight = maxTop;
            _gpu.Upload(command, _upperCells, MemoryMarshal.AsBytes(upper.AsSpan()));
        }
        else
        {
            _maxUpperHeight = 1f;
        }
        _uploadedMap = map;
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct GpuSprite(Vector2 Position, uint Layer, uint Owner, Vector2 Scale, float Elevation, uint Kind);
    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct GpuLightEnvironment(
        Vector4 AmbientOutdoor, Vector4 AmbientIndoor, Vector4 SunDirection, Vector4 SunColor, Vector4 SkyTint,
        uint LightCount, uint EnvFlags, uint Pad0, uint Pad1);
    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct GpuLight(
        Vector4 PositionRange, Vector4 ColorFalloff, Vector4 DirectionParam, Vector4 RightParam,
        uint Kind, uint Flags, uint Pad0, uint Pad1);

    private GpuLight[] CollectVisibleLights(RenderFrame frame)
    {
        var planeLength = frame.Plane.Length();
        var right = planeLength > 1e-5f ? frame.Plane / planeLength : new Vector2(frame.Direction.Y, -frame.Direction.X);
        var frustumScale = MathF.Sqrt(1f + planeLength * planeLength);
        var renderDistance = _settings.RenderDistance;
        var candidates = new List<(float Score, GpuLight Light)>();
        void AddRange(IReadOnlyList<Light> source)
        {
            for (var i = 0; i < source.Count; i++)
            {
                var light = source[i];
                if (light.Intensity <= 0 || light.Range <= 0) continue;
                var relative = new Vector2(light.Position.X - frame.Position.X, light.Position.Y - frame.Position.Y);
                var reach = light.BoundingRadius;
                var distance = relative.Length();
                if (renderDistance > 0 && distance - reach > renderDistance) continue;
                var forward = Vector2.Dot(relative, frame.Direction);
                if (forward + reach <= 0) continue;
                var side = MathF.Abs(Vector2.Dot(relative, right));
                var halfSpan = MathF.Max(0, forward) * planeLength + reach * frustumScale;
                if (side > halfSpan) continue;
                candidates.Add((distance - reach * 0.25f, PackLight(light)));
            }
        }
        AddRange(frame.Map.Lights);
        AddRange(frame.DynamicLights);
        if (candidates.Count == 0) return [];
        candidates.Sort((a, b) => a.Score.CompareTo(b.Score));
        var count = Math.Min(candidates.Count, MaxGpuLights);
        var result = new GpuLight[count];
        for (var i = 0; i < count; i++) result[i] = candidates[i].Light;
        return result;
    }

    private static GpuLight PackLight(Light light)
    {
        var colorFalloff = new Vector4(light.Color * light.Intensity, light.FalloffRadius > 0 ? light.FalloffRadius : 0.75f);
        var posRange = new Vector4(light.Position, light.Range);
        Vector4 dirParam = default, rightParam = default;
        if (light.Kind == LightKind.Spot)
        {
            var dir = light.Direction.LengthSquared() >= 1e-8f ? Vector3.Normalize(light.Direction) : new(0f, 0f, -1f);
            var outer = Math.Clamp(light.OuterConeDegrees, 0.1f, 90f) * MathF.PI / 180f;
            var inner = Math.Clamp(light.InnerConeDegrees, 0f, light.OuterConeDegrees) * MathF.PI / 180f;
            dirParam = new(dir, MathF.Cos(outer));
            rightParam = new(Vector3.Zero, MathF.Cos(inner));
        }
        else if (light.Kind == LightKind.Area)
        {
            var normal = light.Direction.LengthSquared() >= 1e-8f ? Vector3.Normalize(light.Direction) : new(0f, 0f, -1f);
            var right = Light.OrthonormalRight(normal, light.Right);
            dirParam = new(normal, MathF.Max(0.001f, light.Size.X * 0.5f));
            rightParam = new(right, MathF.Max(0.001f, light.Size.Y * 0.5f));
        }
        return new(posRange, colorFalloff, dirParam, rightParam, (uint)light.Kind, (uint)light.Flags, 0, 0);
    }

    private static GpuLightEnvironment PackLightEnvironment(SceneLighting lighting, uint lightCount)
    {
        var ambientOut = new Vector4(lighting.Ambient.Color * lighting.Ambient.Intensity, lighting.SpecularIntensity);
        var ambientIn = new Vector4(lighting.Ambient.EffectiveIndoorColor * lighting.Ambient.EffectiveIndoorIntensity,
            MathF.Max(1f, lighting.SpecularPower));
        uint envFlags = lighting.LegacySideShading ? 4u : 0u;
        Vector4 sunDir = default;
        Vector4 sunColor = new(Vector3.One, lighting.SkyBrightness);
        if (lighting.Directional is { } sun && sun.Intensity > 0)
        {
            sunDir = new(-sun.NormalizedDirection, sun.Intensity);
            sunColor = new(sun.Color, lighting.SkyBrightness);
            if (sun.CastShadows) envFlags |= 1u;
            if (sun.SkyVisibleOnly) envFlags |= 2u;
        }
        return new(ambientOut, ambientIn, sunDir, sunColor, new(lighting.SkyTint, 0f), lightCount, envFlags, 0, 0);
    }

    public void Render(RenderFrame frame) => _frame = frame;

    public SDL.Rect GetPresentationBounds(int width, int height)
    {
        if (width <= 0 || height <= 0) return default;

        var scale = Math.Min((double)width / _width, (double)height / _height);
        var fittedWidth = Math.Max(1, (int)Math.Round(_width * scale));
        var fittedHeight = Math.Max(1, (int)Math.Round(_height * scale));
        return new SDL.Rect {
            X = (width - fittedWidth) / 2, Y = (height - fittedHeight) / 2,
            W = fittedWidth, H = fittedHeight
        };
    }

    private void RenderWorldCommands(nint command, RenderFrame frame, bool forceFullColumns = false)
    {
        // Retained ray columns contain cell indices from the previous map.
        _fresh |= !ReferenceEquals(_uploadedMap, frame.Map);
        UploadMap(command, frame.Map);
        var skyTexture = LoadSky(command, frame.Map.Sky?.Texture);
        // Floor decals sit below other sprites. Elevated horizontal surfaces still sort by distance.
        var visible = frame.Map.Sprites.Concat(frame.DynamicSprites).Where(sprite =>
        {
            var relative = sprite.Position - frame.Position;
            var radius = sprite.Kind == SpriteKind.GroundPlane
                ? sprite.Scale.Length() * .5f
                : sprite.MaximumViewWidth * .5f;
            return (_settings.RenderDistance <= 0 || relative.Length() - radius <= _settings.RenderDistance) &&
                Vector2.Dot(relative, frame.Direction) + radius > 0;
        }).OrderBy(sprite => sprite.Kind != SpriteKind.GroundPlane || sprite.Elevation > -.49f)
            .ThenByDescending(sprite => Vector2.DistanceSquared(sprite.Position, frame.Position)).Select(sprite =>
        {
            var index = sprite.ViewFrame(frame.Position, _clock.Elapsed.TotalSeconds);
            return new GpuSprite(sprite.Position, sprite.TextureLayer + (uint)index, sprite.OwnerCell,
                new(sprite.ViewWidth(index), sprite.Scale.Y), sprite.Elevation, sprite.ViewKind(index));
        }).ToArray();
        if (visible.Length > _spriteCapacity || _spriteBuffer == 0)
        {
            ReleaseBuffer(ref _spriteBuffer); _spriteCapacity = Math.Max(16, visible.Length * 2);
            _spriteBuffer = _gpu.Buffer((uint)_spriteCapacity * 32, SDL.GPUBufferUsageFlags.GraphicsStorageRead);
        }
        _gpu.Upload(command, _spriteBuffer, MemoryMarshal.AsBytes(visible.AsSpan()));
        var visibleLights = CollectVisibleLights(frame);
        if (visibleLights.Length > _lightCapacity || _lightBuffer == 0)
        {
            ReleaseBuffer(ref _lightBuffer); _lightCapacity = Math.Max(16, visibleLights.Length * 2);
            _lightBuffer = _gpu.Buffer((uint)_lightCapacity * 80, SDL.GPUBufferUsageFlags.GraphicsStorageRead);
        }
        if (visibleLights.Length > 0)
            _gpu.Upload(command, _lightBuffer, MemoryMarshal.AsBytes(visibleLights.AsSpan()));
        var step = _fresh || forceFullColumns ? 1 : _settings.ColumnInterlaceFactor;
        var camera = new float[] { frame.Position.X, frame.Position.Y, frame.Direction.X, frame.Direction.Y,
            frame.Plane.X, frame.Plane.Y, _width, _height, frame.Pitch, frame.Elevation,
            _settings.RenderDistance, _settings.FogStartDistance, step, _phase % step, 0, 0 };
        var laneWidth = frame.Map.RoadMarkings.Count > 0 ? frame.Map.RoadLaneWidth : 0;
        var mapInfo = new uint[] { (uint)frame.Map.Width, (uint)frame.Map.Height, (uint)visible.Length,
            BitConverter.SingleToUInt32Bits(laneWidth) };
        var cameraBytes = MemoryMarshal.AsBytes(camera.AsSpan()); var mapBytes = MemoryMarshal.AsBytes(mapInfo.AsSpan());
        SDL.PushGPUComputeUniformData(command, 0, cameraBytes, (uint)cameraBytes.Length);
        SDL.PushGPUComputeUniformData(command, 1, mapBytes, (uint)mapBytes.Length);
        var compute = SDL.BeginGPUComputePass(command, ReadOnlySpan<SDL.GPUStorageTextureReadWriteBinding>.Empty, 0,
            [new SDL.GPUStorageBufferReadWriteBinding { Buffer = _rays }], 1);
        SDL.BindGPUComputePipeline(compute, _compute);
        SDL.BindGPUComputeStorageBuffers(compute, 0, new[] { _cells }, 1);
        SDL.DispatchGPUCompute(compute, (uint)((_width + step * 64 - 1) / (step * 64)), 1, 1);
        SDL.EndGPUComputePass(compute);
        SDL.PushGPUFragmentUniformData(command, 0, cameraBytes, (uint)cameraBytes.Length);
        SDL.PushGPUFragmentUniformData(command, 1, mapBytes, (uint)mapBytes.Length);
        var fog = frame.Map.FogColor ?? new(.62f, .67f, .70f);
        var sky = new uint[] { BitConverter.SingleToUInt32Bits((frame.Map.Sky?.RotationDegrees ?? 0) / 360),
            BitConverter.SingleToUInt32Bits(frame.Map.Sky == null ? 0 : 1), BitConverter.SingleToUInt32Bits(_maxUpperHeight), 0, BitConverter.SingleToUInt32Bits(_layers),
            BitConverter.SingleToUInt32Bits(fog.X), BitConverter.SingleToUInt32Bits(fog.Y), BitConverter.SingleToUInt32Bits(fog.Z) };
        SDL.PushGPUFragmentUniformData(command, 2, MemoryMarshal.AsBytes(sky.AsSpan()), 32);
        var lightEnv = PackLightEnvironment(frame.Lighting ?? frame.Map.Lighting ?? SceneLighting.Unlit, (uint)visibleLights.Length);
        SDL.PushGPUFragmentUniformData(command, 3, MemoryMarshal.AsBytes(MemoryMarshal.CreateReadOnlySpan(ref lightEnv, 1)), 96);
        SDL.PushGPUVertexUniformData(command, 0, cameraBytes, (uint)cameraBytes.Length);
        var pass = SDL.BeginGPURenderPass(command, [new SDL.GPUColorTargetInfo { Texture = _world,
            LoadOp = _fresh || forceFullColumns ? SDL.GPULoadOp.Clear : SDL.GPULoadOp.Load, StoreOp = SDL.GPUStoreOp.Store }], 1, 0);
        SDL.BindGPUGraphicsPipeline(pass, _walls);
        SDL.BindGPUFragmentSamplers(pass, 0, new[] { Binding(_textures, _clamp), Binding(_textures, _repeat), Binding(skyTexture, _skySampler) }, 3);
        SDL.BindGPUFragmentStorageBuffers(pass, 0, new[] { _rays, _cells, _materials, _roadMarkings, _lightBuffer, _upperCells }, 6);
        SDL.DrawGPUPrimitives(pass, 3, 1, 0, 0);
        SDL.BindGPUGraphicsPipeline(pass, _sprites);
        SDL.BindGPUVertexStorageBuffers(pass, 0, new[] { _spriteBuffer }, 1);
        SDL.BindGPUFragmentSamplers(pass, 0, new[] { Binding(_textures, _clamp) }, 1);
        SDL.BindGPUFragmentStorageBuffers(pass, 0, new[] { _rays, _cells, _lightBuffer, _upperCells }, 4);
        SDL.DrawGPUPrimitives(pass, 6, (uint)visible.Length, 0, 0);
        SDL.EndGPURenderPass(pass);
        _fresh = false;
        _phase = (_phase + 1) % _settings.ColumnInterlaceFactor;
    }

    /// <summary>Submit the queued world and premultiplied UI together on the window thread.</summary>
    public bool Present(SKBitmap ui, bool renderWorld = true)
    {
        ui = CompositeUi(ui);
        var command = GpuDevice.Require(SDL.AcquireGPUCommandBuffer(_gpu.Handle));
        try
        {
            GpuDevice.Check(SDL.WaitAndAcquireGPUSwapchainTexture(command, _gpu.Window, out var swapchain, out var width, out var height));
            if (swapchain == 0) { SDL.CancelGPUCommandBuffer(command); command = 0; return false; }
            if (_uiWidth != ui.Width || _uiHeight != ui.Height)
            {
                ReleaseTexture(ref _uiTexture); _uiWidth = ui.Width; _uiHeight = ui.Height;
                _uiTexture = _gpu.Texture((uint)ui.Width, (uint)ui.Height);
            }
            _gpu.UploadTexture(command, _uiTexture, ui.GetPixels(), (uint)ui.Width, (uint)ui.Height);
            if (renderWorld)
            {
                RenderWorldCommands(command, _frame);
                // Preserve the world texture for the next frame's interlaced columns.
                SDL.BlitGPUTexture(command, new SDL.GPUBlitInfo {
                    Source = new() { Texture = _world, W = (uint)_width, H = (uint)_height },
                    Destination = new() { Texture = _presentation, W = (uint)_width, H = (uint)_height },
                    Filter = SDL.GPUFilter.Nearest, LoadOp = SDL.GPULoadOp.DontCare });
            }
            var dimensions = new float[] { _width, _height, 0, 0 };
            SDL.PushGPUFragmentUniformData(command, 0, MemoryMarshal.AsBytes(dimensions.AsSpan()), 16);
            var pass = SDL.BeginGPURenderPass(command, [new SDL.GPUColorTargetInfo { Texture = _presentation,
                LoadOp = renderWorld ? SDL.GPULoadOp.Load : SDL.GPULoadOp.Clear, ClearColor = new() { A = 1 }, StoreOp = SDL.GPUStoreOp.Store }], 1, 0);
            SDL.BindGPUGraphicsPipeline(pass, _uiPipeline);
            SDL.BindGPUFragmentSamplers(pass, 0, new[] { Binding(_uiTexture, _clamp) }, 1);
            SDL.DrawGPUPrimitives(pass, 3, 1, 0, 0); SDL.EndGPURenderPass(pass);
            var bounds = GetPresentationBounds((int)width, (int)height);
            SDL.BlitGPUTexture(command, new SDL.GPUBlitInfo {
                Source = new() { Texture = _presentation, W = (uint)_width, H = (uint)_height },
                Destination = new() { Texture = swapchain, X = (uint)bounds.X, Y = (uint)bounds.Y, W = (uint)bounds.W, H = (uint)bounds.H },
                Filter = SDL.GPUFilter.Linear, LoadOp = SDL.GPULoadOp.Clear, ClearColor = new() { A = 1 } });
            GpuDevice.Check(SDL.SubmitGPUCommandBuffer(command)); command = 0;
            return true;
        }
        finally { if (command != 0) SDL.CancelGPUCommandBuffer(command); }
    }

    /// <summary>Downloads the current 3D world target to CPU memory (rendering one full-column frame if needed).</summary>
    public SKBitmap CaptureWorldBitmap(bool forceRender = false)
    {
        if (_cells == 0 || _frame.Map == null)
        {
            var fallback = new SKBitmap(new SKImageInfo(1, 1, SKColorType.Rgba8888, SKAlphaType.Premul));
            fallback.Erase(SKColors.Black);
            return fallback;
        }
        var transfer = GpuDevice.Require(SDL.CreateGPUTransferBuffer(_gpu.Handle, new() {
            Size = (uint)(_width * _height * 4), Usage = SDL.GPUTransferBufferUsage.Download }));
        nint fence = 0;
        try
        {
            var command = GpuDevice.Require(SDL.AcquireGPUCommandBuffer(_gpu.Handle));
            if (_fresh || forceRender) RenderWorldCommands(command, _frame, forceFullColumns: true);
            var copy = SDL.BeginGPUCopyPass(command);
            SDL.DownloadFromGPUTexture(copy, new SDL.GPUTextureRegion { Texture = _world, W = (uint)_width, H = (uint)_height, D = 1 },
                new SDL.GPUTextureTransferInfo { TransferBuffer = transfer, PixelsPerRow = (uint)_width, RowsPerLayer = (uint)_height });
            SDL.EndGPUCopyPass(copy);
            fence = GpuDevice.Require(SDL.SubmitGPUCommandBufferAndAcquireFence(command));
            GpuDevice.Check(SDL.WaitForGPUFences(_gpu.Handle, true, new[] { fence }, 1));
            var pointer = GpuDevice.Require(SDL.MapGPUTransferBuffer(_gpu.Handle, transfer, false));
            var world = new SKBitmap(new SKImageInfo(_width, _height, SKColorType.Rgba8888, SKAlphaType.Premul));
            new ReadOnlySpan<byte>((void*)pointer, _width * _height * 4).CopyTo(new Span<byte>((void*)world.GetPixels(), _width * _height * 4));
            SDL.UnmapGPUTransferBuffer(_gpu.Handle, transfer);
            return world;
        }
        finally { if (fence != 0) SDL.ReleaseGPUFence(_gpu.Handle, fence); SDL.ReleaseGPUTransferBuffer(_gpu.Handle, transfer); }
    }

    private static SDL.GPUTextureSamplerBinding Binding(nint texture, nint sampler) => new() { Texture = texture, Sampler = sampler };
    private SKBitmap CompositeUi(SKBitmap ui)
    {
        if (_frame.Overlays.Count == 0) return ui;
        if (_composite == null || _composite.Width != ui.Width || _composite.Height != ui.Height)
        { _composite?.Dispose(); _composite = new(new SKImageInfo(ui.Width, ui.Height, SKColorType.Rgba8888, SKAlphaType.Premul)); }
        using var canvas = new SKCanvas(_composite); canvas.Clear(SKColors.Transparent);
        foreach (var overlay in _frame.Overlays)
        {
            if ((uint)overlay.Texture >= _overlays.Count) throw new InvalidDataException("Screen overlay references an unloaded texture.");
            var image = _overlays[overlay.Texture]; var size = overlay.Size * new Vector2(ui.Width, ui.Height);
            var origin = -overlay.Pivot * size; var uv = overlay.UV;
            canvas.Save(); canvas.Translate(overlay.Position.X * ui.Width, overlay.Position.Y * ui.Height); canvas.RotateRadians(overlay.Rotation);
            canvas.DrawBitmap(image, new SKRect(uv.X * image.Width, uv.Y * image.Height, (uv.X + uv.Z) * image.Width, (uv.Y + uv.W) * image.Height),
                new SKRect(origin.X, origin.Y, origin.X + size.X, origin.Y + size.Y));
            canvas.Restore();
        }
        canvas.DrawBitmap(ui, 0, 0); return _composite;
    }
    public void SaveScreenshot(string path, SKBitmap ui, bool validateWorld = true)
    {
        ui = CompositeUi(ui);
        using var world = CaptureWorldBitmap();
        if (validateWorld)
        {
            // Validate actual GPU output, independently of the HUD.
            var colors = new HashSet<uint>();
            var pixels = new ReadOnlySpan<uint>((void*)world.GetPixels(), _width * _height);
            for (var i = 0; i < pixels.Length; i += 13) colors.Add(pixels[i]);
            if (colors.Count < 32) throw new InvalidDataException($"GPU output has only {colors.Count} distinct colors.");
        }
        using var result = new SKBitmap(new SKImageInfo(ui.Width, ui.Height, SKColorType.Rgba8888, SKAlphaType.Premul));
        using (var canvas = new SKCanvas(result)) { canvas.DrawBitmap(world, new SKRect(0, 0, ui.Width, ui.Height)); canvas.DrawBitmap(ui, 0, 0); }
        using var image = SKImage.FromBitmap(result); using var encoded = image.Encode(SKEncodedImageFormat.Png, 100);
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(path))!); using var output = File.Create(path); encoded.SaveTo(output);
    }
    private void ReleaseTexture(ref nint texture) { if (texture != 0) SDL.ReleaseGPUTexture(_gpu.Handle, texture); texture = 0; }
    private void ReleaseBuffer(ref nint buffer) { if (buffer != 0) SDL.ReleaseGPUBuffer(_gpu.Handle, buffer); buffer = 0; }
    public void ReleaseScene()
    {
        SDL.WaitForGPUIdle(_gpu.Handle);
        ReleaseBuffer(ref _cells); ReleaseBuffer(ref _upperCells); ReleaseBuffer(ref _materials); ReleaseBuffer(ref _roadMarkings); ReleaseBuffer(ref _spriteBuffer); ReleaseBuffer(ref _lightBuffer);
        ReleaseTexture(ref _textures); _uploadedMap = null; _spriteCapacity = 0; _lightCapacity = 0; _maxUpperHeight = 1f; _fresh = true;
        foreach (var texture in _skyTextures.Values) SDL.ReleaseGPUTexture(_gpu.Handle, texture);
        _skyTextures.Clear();
        foreach (var overlay in _overlays) overlay.Dispose(); _overlays.Clear();
    }
    public void Dispose()
    {
        ReleaseScene(); ReleaseBuffer(ref _rays); ReleaseTexture(ref _world); ReleaseTexture(ref _presentation); ReleaseTexture(ref _uiTexture);
        foreach (var item in _pipelines) SDL.ReleaseGPUGraphicsPipeline(_gpu.Handle, item);
        foreach (var item in _shaders) SDL.ReleaseGPUShader(_gpu.Handle, item);
        foreach (var item in _samplers) SDL.ReleaseGPUSampler(_gpu.Handle, item);
        SDL.ReleaseGPUComputePipeline(_gpu.Handle, _compute);
        _composite?.Dispose();
    }
}
