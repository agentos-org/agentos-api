import '../../locator.dart';

/// An id conflict found during assembly: [dropped] is excluded from routing because it has the same id as [kept].
class ModelIdConflict {
  const ModelIdConflict({
    required this.id,
    required this.kept,
    required this.dropped,
  });

  /// The conflicting id.
  final String id;

  /// The model that is kept.
  final LlmModelInfo kept;

  /// The model that is dropped.
  final LlmModelInfo dropped;
}

/// Result of [dedupeModelsById].
class ModelListDedupResult {
  const ModelListDedupResult({required this.models, required this.conflicts});

  /// The de-duplicated model list, keeping the relative order of the input.
  final List<LlmModelInfo> models;

  /// The duplicates that were dropped; empty when there are no conflicts.
  final List<ModelIdConflict> conflicts;
}

/// De-duplicate a model list by id: only one model is kept per id and the rest are excluded from routing.
///
/// Keep rule: first-party models (local / platform / custom) take priority over app models; within the same tier the one appearing first in the list wins.
/// This way an app model with the same id as a first-party model is only dropped, rather than shadowing the first-party model
/// or silently being "first come, first served" in routing. Empty ids do not take part in de-duplication.
ModelListDedupResult dedupeModelsById(List<LlmModelInfo> models) {
  final winners = <String, LlmModelInfo>{};
  for (final model in models) {
    if (model.id.isEmpty || model.isAppModel) continue;
    winners.putIfAbsent(model.id, () => model);
  }
  for (final model in models) {
    if (model.id.isEmpty || !model.isAppModel) continue;
    winners.putIfAbsent(model.id, () => model);
  }

  final kept = <LlmModelInfo>[];
  final conflicts = <ModelIdConflict>[];
  for (final model in models) {
    if (model.id.isEmpty) {
      kept.add(model);
      continue;
    }
    final winner = winners[model.id]!;
    if (identical(winner, model)) {
      kept.add(model);
    } else {
      conflicts.add(
        ModelIdConflict(id: model.id, kept: winner, dropped: model),
      );
    }
  }
  return ModelListDedupResult(models: kept, conflicts: conflicts);
}

/// Determine the final `id` to output for each model in the OpenAI-compatible model list (`/modelkit/chat/models`).
///
/// [labels] corresponds one-to-one with [models] and holds each model's menu label (`alias (name)` / `name`, may be null).
/// When a label is unique within the whole list the label is output; when a label is missing or conflicts with another model's label,
/// all conflicting entries fall back to their real id (the real id is unique within the list, so the client can always address it precisely).
List<String> resolveMenuIds({
  required List<LlmModelInfo> models,
  required List<String?> labels,
}) {
  assert(models.length == labels.length);
  final counts = <String, int>{};
  for (final label in labels) {
    if (label == null) continue;
    counts[label] = (counts[label] ?? 0) + 1;
  }
  return [
    for (var i = 0; i < models.length; i++)
      (labels[i] != null && counts[labels[i]] == 1) ? labels[i]! : models[i].id,
  ];
}
