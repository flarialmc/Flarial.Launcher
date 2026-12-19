using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading.Tasks;
using Flarial.Runtime.Core;

namespace Flarial.Runtime.Services;

[JsonSerializable(typeof(Promotion[]), TypeInfoPropertyName = "E9E95F2BEF924613A6325AEE63DDBD01")]
[JsonSerializable(typeof(List<string>), TypeInfoPropertyName = "F4FC4BA6794F4ED8AEFE9D442F3B5079")]
[JsonSerializable(typeof(Dictionary<string, string>), TypeInfoPropertyName = "DA7263A0B74B493AA6B40C53B3BC33B0")]
[JsonSerializable(typeof(Dictionary<string, Dictionary<string, string[]>>), TypeInfoPropertyName = "C825DA81D1D848FE88B8AB77A0BFA706")]
[JsonSerializable(typeof(LegacyVisualsManifest), TypeInfoPropertyName = "A615650D97844B9A99C67584BE9968A0")]
sealed partial class JsonService : JsonSerializerContext;

public static class JsonServiceExtensions
{
    extension(JsonSerializerContext context)
    {
        public string Write<T>(T value) => JsonSerializer.Serialize(value, typeof(T), context);

        public void Write<T>(Stream stream, T value) => JsonSerializer.Serialize(stream, value, typeof(T), context);

        public T Read<T>(Stream stream) => (T)JsonSerializer.Deserialize(stream, typeof(T), context)!;

        public async Task<T> ReadAsync<T>(Stream stream) => (T)(await JsonSerializer.DeserializeAsync(stream, typeof(T), context))!;
    }
}