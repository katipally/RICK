import Foundation
import MLX
import MLXNN

/// The text tower of EmbeddingGemma 2, written from mlx-vlm's `embedding_gemma2` (the reference DigUp checks its own runtime against).
/// A bidirectional Gemma 4 style encoder: sliding and full attention layers, per layer inputs, mean pooling over the 768 wide projection.
struct EmbeddingGemmaConfig: Decodable {
    struct Override: Decodable { var head_dim: Int?; var num_key_value_heads: Int? }
    struct Theta: Decodable { let rope_theta: Float }
    struct Rope: Decodable { let full_attention: Theta; let sliding_attention: Theta }
    struct Text: Decodable {
        let hidden_size: Int, intermediate_size: Int, num_hidden_layers: Int, num_attention_heads: Int, num_key_value_heads: Int, head_dim: Int
        let hidden_size_per_layer_input: Int, embedding_dim: Int, sliding_window: Int, vocab_size: Int
        let rms_norm_eps: Float
        let layer_types: [String]
        let per_layer_config: [String: Override]
        let rope_parameters: Rope
    }
    struct Quantization: Decodable { let group_size: Int, bits: Int }
    let text_config: Text
    let quantization: Quantization?
}

private final class Attention: Module {
    let heads: Int, kvHeads: Int, headDim: Int, eps: Float
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm
    @ModuleInfo var rope: RoPE

    init(_ c: EmbeddingGemmaConfig.Text, layer: Int) {
        let override = c.per_layer_config[String(format: "%02d", layer)]
        headDim = override?.head_dim ?? c.head_dim
        kvHeads = override?.num_key_value_heads ?? c.num_key_value_heads
        heads = c.num_attention_heads
        eps = c.rms_norm_eps
        _qProj.wrappedValue = Linear(c.hidden_size, heads * headDim, bias: false)
        _kProj.wrappedValue = Linear(c.hidden_size, kvHeads * headDim, bias: false)
        _vProj.wrappedValue = Linear(c.hidden_size, kvHeads * headDim, bias: false)
        _oProj.wrappedValue = Linear(heads * headDim, c.hidden_size, bias: false)
        _qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: eps)
        _kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: eps)
        let theta = c.layer_types[layer] == "full_attention" ? c.rope_parameters.full_attention : c.rope_parameters.sliding_attention
        _rope.wrappedValue = RoPE(dimensions: headDim, traditional: false, base: theta.rope_theta)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, mask: MLXArray) -> MLXArray {
        let (b, l) = (x.dim(0), x.dim(1))
        let q = rope(qNorm(qProj(x).reshaped(b, l, heads, -1)).transposed(0, 2, 1, 3))
        let k = rope(kNorm(kProj(x).reshaped(b, l, kvHeads, -1)).transposed(0, 2, 1, 3))
        let raw = vProj(x).reshaped(b, l, kvHeads, -1)
        let v = MLXFast.rmsNorm(raw, weight: MLXArray.ones([headDim], dtype: raw.dtype), eps: eps).transposed(0, 2, 1, 3)
        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: 1, mask: .array(mask))
        return oProj(out.transposed(0, 2, 1, 3).reshaped(b, l, -1))
    }
}

private final class MLP: Module {
    @ModuleInfo(key: "gate_proj") var gate: Linear
    @ModuleInfo(key: "up_proj") var up: Linear
    @ModuleInfo(key: "down_proj") var down: Linear

    init(_ c: EmbeddingGemmaConfig.Text) {
        _gate.wrappedValue = Linear(c.hidden_size, c.intermediate_size, bias: false)
        _up.wrappedValue = Linear(c.hidden_size, c.intermediate_size, bias: false)
        _down.wrappedValue = Linear(c.intermediate_size, c.hidden_size, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { down(geluApproximate(gate(x)) * up(x)) }
}

private final class PerLayerBlock: Module {
    @ModuleInfo(key: "per_layer_input_gate") var gate: Linear
    @ModuleInfo(key: "per_layer_projection") var projection: Linear
    @ModuleInfo(key: "post_per_layer_input_norm") var norm: RMSNorm

    init(_ c: EmbeddingGemmaConfig.Text) {
        _gate.wrappedValue = Linear(c.hidden_size, c.hidden_size_per_layer_input, bias: false)
        _projection.wrappedValue = Linear(c.hidden_size_per_layer_input, c.hidden_size, bias: false)
        _norm.wrappedValue = RMSNorm(dimensions: c.hidden_size, eps: c.rms_norm_eps)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, _ input: MLXArray) -> MLXArray { x + norm(projection(geluApproximate(gate(x)) * input)) }
}

private final class Layer: Module {
    @ModuleInfo(key: "self_attn") var attention: Attention
    @ModuleInfo var mlp: MLP
    @ModuleInfo(key: "input_layernorm") var inputNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionNorm: RMSNorm
    @ModuleInfo(key: "pre_feedforward_layernorm") var preFeedforwardNorm: RMSNorm
    @ModuleInfo(key: "post_feedforward_layernorm") var postFeedforwardNorm: RMSNorm
    @ModuleInfo(key: "ple_block") var perLayer: PerLayerBlock
    @ParameterInfo(key: "layer_scalar") var scalar: MLXArray

    init(_ c: EmbeddingGemmaConfig.Text, layer: Int) {
        _attention.wrappedValue = Attention(c, layer: layer)
        _mlp.wrappedValue = MLP(c)
        _inputNorm.wrappedValue = RMSNorm(dimensions: c.hidden_size, eps: c.rms_norm_eps)
        _postAttentionNorm.wrappedValue = RMSNorm(dimensions: c.hidden_size, eps: c.rms_norm_eps)
        _preFeedforwardNorm.wrappedValue = RMSNorm(dimensions: c.hidden_size, eps: c.rms_norm_eps)
        _postFeedforwardNorm.wrappedValue = RMSNorm(dimensions: c.hidden_size, eps: c.rms_norm_eps)
        _perLayer.wrappedValue = PerLayerBlock(c)
        _scalar.wrappedValue = MLXArray.ones([1])
        super.init()
    }

    func callAsFunction(_ x: MLXArray, mask: MLXArray, perLayerInput: MLXArray) -> MLXArray {
        var h = x + postAttentionNorm(attention(inputNorm(x), mask: mask))
        h = h + postFeedforwardNorm(mlp(preFeedforwardNorm(h)))
        return perLayer(h, perLayerInput) * scalar
    }
}

private final class PerLayerInputs: Module {
    let layers: Int, width: Int, scale: Float
    @ModuleInfo(key: "per_layer_model_projection") var projection: Linear
    @ModuleInfo(key: "per_layer_projection_norm") var norm: RMSNorm

    init(_ c: EmbeddingGemmaConfig.Text) {
        layers = c.num_hidden_layers
        width = c.hidden_size_per_layer_input
        scale = 1 / Float(c.hidden_size).squareRoot()
        _projection.wrappedValue = Linear(c.hidden_size, layers * width, bias: false)
        _norm.wrappedValue = RMSNorm(dimensions: width, eps: c.rms_norm_eps)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        norm((projection(x) * scale).reshaped(x.dim(0), x.dim(1), layers, width))
    }
}

private final class TextModel: Module {
    let c: EmbeddingGemmaConfig.Text
    @ModuleInfo(key: "embed_tokens") var embed: Embedding
    @ModuleInfo var ple: PerLayerInputs
    @ModuleInfo var layers: [Layer]
    @ModuleInfo var norm: RMSNorm
    @ModuleInfo(key: "embedding_projection") var projection: Linear

    init(_ c: EmbeddingGemmaConfig.Text) {
        self.c = c
        _embed.wrappedValue = Embedding(embeddingCount: c.vocab_size, dimensions: c.hidden_size)
        _ple.wrappedValue = PerLayerInputs(c)
        _layers.wrappedValue = (0..<c.num_hidden_layers).map { Layer(c, layer: $0) }
        _norm.wrappedValue = RMSNorm(dimensions: c.hidden_size, eps: c.rms_norm_eps)
        _projection.wrappedValue = Linear(c.hidden_size, c.embedding_dim, bias: false)
        super.init()
    }

    /// `valid` is 1 for real tokens and 0 for padding, shape [batch, length].
    func callAsFunction(_ ids: MLXArray, valid: MLXArray) -> MLXArray {
        var h = embed(ids)
        h = h * MLXArray(Float(c.hidden_size).squareRoot(), dtype: h.dtype)
        let length = ids.dim(1)
        let positions = MLXArray(0..<Int32(length))
        let full = valid.asType(.bool)[0..., .newAxis, .newAxis, 0...]
        // Inclusive, as in mlx-vlm's `embedding_gemma2` this is written from; transformers' Gemma 3 uses `<`. Prompts are cut at 96 tokens, far inside the window.
        let band = abs(positions[0..., .newAxis] - positions[.newAxis, 0...]) .<= Int32(c.sliding_window)
        let sliding = full .&& band
        let inputs = ple(h)
        for (i, layer) in layers.enumerated() {
            h = layer(h, mask: c.layer_types[i] == "sliding_attention" ? sliding : full, perLayerInput: inputs[0..., 0..., i])
        }
        return projection(norm(h))
    }
}

/// Weights and config of one installed model folder, ready to embed token ids.
final class EmbeddingGemmaNetwork: @unchecked Sendable {
    private let model: Root
    let dimensions: Int

    private final class Root: Module {
        @ModuleInfo(key: "language_model") var languageModel: TextModel
        init(_ c: EmbeddingGemmaConfig.Text) {
            _languageModel.wrappedValue = TextModel(c)
            super.init()
        }
    }

    init(folder: URL) throws {
        let config = try JSONDecoder().decode(EmbeddingGemmaConfig.self, from: Data(contentsOf: folder.appendingPathComponent("config.json")))
        let text = config.text_config
        let root = Root(text)
        let weights = try loadArrays(url: folder.appendingPathComponent("model.safetensors"))
        if let q = config.quantization {
            quantize(model: root, groupSize: q.group_size, bits: q.bits) { path, _ in weights["\(path).scales"] != nil }
        }
        try root.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        eval(root)
        model = root
        dimensions = text.embedding_dim
    }

    /// Mean pooled, unit length vectors for token id lists, each starting with bos and ending with eos.
    func embed(_ batch: [[Int32]]) -> [[Float]] {
        let length = batch.map(\.count).max() ?? 0
        guard length > 0 else { return [] }
        let ids = MLXArray(batch.flatMap { $0 + Array(repeating: 0, count: length - $0.count) }, [batch.count, length])
        let valid = MLXArray(batch.flatMap { Array(repeating: Float(1), count: $0.count) + Array(repeating: 0, count: length - $0.count) }, [batch.count, length])
        let hidden = model.languageModel(ids, valid: valid).asType(.float32)
        let weights = valid[0..., 0..., .newAxis]
        let pooled = (hidden * weights).sum(axis: 1) / maximum(weights.sum(axis: 1), 1e-9)
        let unit = pooled / sqrt((pooled * pooled).sum(axis: -1, keepDims: true))
        eval(unit)
        return (0..<batch.count).map { unit[$0].asArray(Float.self) }
    }
}
