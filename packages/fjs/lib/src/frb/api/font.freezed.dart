// GENERATED CODE - DO NOT MODIFY BY HAND
// coverage:ignore-file
// ignore_for_file: type=lint
// ignore_for_file: unused_element, deprecated_member_use, deprecated_member_use_from_same_package, use_function_type_syntax_for_parameters, unnecessary_const, avoid_init_to_null, invalid_override_different_default_values_named, prefer_expression_function_bodies, annotate_overrides, invalid_annotation_target, unnecessary_question_mark

part of 'font.dart';

// **************************************************************************
// FreezedGenerator
// **************************************************************************

// dart format off
T _$identity<T>(T value) => value;

/// @nodoc
mixin _$FontError {
  String get field0;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FontErrorCopyWith<FontError> get copyWith =>
      _$FontErrorCopyWithImpl<FontError>(this as FontError, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FontError &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode => Object.hash(runtimeType, field0);

  @override
  String toString() {
    return 'FontError(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FontErrorCopyWith<$Res> {
  factory $FontErrorCopyWith(FontError value, $Res Function(FontError) _then) =
      _$FontErrorCopyWithImpl;
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$FontErrorCopyWithImpl<$Res> implements $FontErrorCopyWith<$Res> {
  _$FontErrorCopyWithImpl(this._self, this._then);

  final FontError _self;
  final $Res Function(FontError) _then;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  @override
  $Res call({
    Object? field0 = null,
  }) {
    return _then(_self.copyWith(
      field0: null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

/// Adds pattern-matching-related methods to [FontError].
extension FontErrorPatterns on FontError {
  /// A variant of `map` that fallback to returning `orElse`.
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case final Subclass value:
  ///     return ...;
  ///   case _:
  ///     return orElse();
  /// }
  /// ```

  @optionalTypeArgs
  TResult maybeMap<TResult extends Object?>({
    TResult Function(FontError_InvalidFormat value)? invalidFormat,
    TResult Function(FontError_LimitExceeded value)? limitExceeded,
    TResult Function(FontError_OutOfRange value)? outOfRange,
    required TResult orElse(),
  }) {
    final _that = this;
    switch (_that) {
      case FontError_InvalidFormat() when invalidFormat != null:
        return invalidFormat(_that);
      case FontError_LimitExceeded() when limitExceeded != null:
        return limitExceeded(_that);
      case FontError_OutOfRange() when outOfRange != null:
        return outOfRange(_that);
      case _:
        return orElse();
    }
  }

  /// A `switch`-like method, using callbacks.
  ///
  /// Callbacks receives the raw object, upcasted.
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case final Subclass value:
  ///     return ...;
  ///   case final Subclass2 value:
  ///     return ...;
  /// }
  /// ```

  @optionalTypeArgs
  TResult map<TResult extends Object?>({
    required TResult Function(FontError_InvalidFormat value) invalidFormat,
    required TResult Function(FontError_LimitExceeded value) limitExceeded,
    required TResult Function(FontError_OutOfRange value) outOfRange,
  }) {
    final _that = this;
    switch (_that) {
      case FontError_InvalidFormat():
        return invalidFormat(_that);
      case FontError_LimitExceeded():
        return limitExceeded(_that);
      case FontError_OutOfRange():
        return outOfRange(_that);
    }
  }

  /// A variant of `map` that fallback to returning `null`.
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case final Subclass value:
  ///     return ...;
  ///   case _:
  ///     return null;
  /// }
  /// ```

  @optionalTypeArgs
  TResult? mapOrNull<TResult extends Object?>({
    TResult? Function(FontError_InvalidFormat value)? invalidFormat,
    TResult? Function(FontError_LimitExceeded value)? limitExceeded,
    TResult? Function(FontError_OutOfRange value)? outOfRange,
  }) {
    final _that = this;
    switch (_that) {
      case FontError_InvalidFormat() when invalidFormat != null:
        return invalidFormat(_that);
      case FontError_LimitExceeded() when limitExceeded != null:
        return limitExceeded(_that);
      case FontError_OutOfRange() when outOfRange != null:
        return outOfRange(_that);
      case _:
        return null;
    }
  }

  /// A variant of `when` that fallback to an `orElse` callback.
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case Subclass(:final field):
  ///     return ...;
  ///   case _:
  ///     return orElse();
  /// }
  /// ```

  @optionalTypeArgs
  TResult maybeWhen<TResult extends Object?>({
    TResult Function(String field0)? invalidFormat,
    TResult Function(String field0)? limitExceeded,
    TResult Function(String field0)? outOfRange,
    required TResult orElse(),
  }) {
    final _that = this;
    switch (_that) {
      case FontError_InvalidFormat() when invalidFormat != null:
        return invalidFormat(_that.field0);
      case FontError_LimitExceeded() when limitExceeded != null:
        return limitExceeded(_that.field0);
      case FontError_OutOfRange() when outOfRange != null:
        return outOfRange(_that.field0);
      case _:
        return orElse();
    }
  }

  /// A `switch`-like method, using callbacks.
  ///
  /// As opposed to `map`, this offers destructuring.
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case Subclass(:final field):
  ///     return ...;
  ///   case Subclass2(:final field2):
  ///     return ...;
  /// }
  /// ```

  @optionalTypeArgs
  TResult when<TResult extends Object?>({
    required TResult Function(String field0) invalidFormat,
    required TResult Function(String field0) limitExceeded,
    required TResult Function(String field0) outOfRange,
  }) {
    final _that = this;
    switch (_that) {
      case FontError_InvalidFormat():
        return invalidFormat(_that.field0);
      case FontError_LimitExceeded():
        return limitExceeded(_that.field0);
      case FontError_OutOfRange():
        return outOfRange(_that.field0);
    }
  }

  /// A variant of `when` that fallback to returning `null`
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case Subclass(:final field):
  ///     return ...;
  ///   case _:
  ///     return null;
  /// }
  /// ```

  @optionalTypeArgs
  TResult? whenOrNull<TResult extends Object?>({
    TResult? Function(String field0)? invalidFormat,
    TResult? Function(String field0)? limitExceeded,
    TResult? Function(String field0)? outOfRange,
  }) {
    final _that = this;
    switch (_that) {
      case FontError_InvalidFormat() when invalidFormat != null:
        return invalidFormat(_that.field0);
      case FontError_LimitExceeded() when limitExceeded != null:
        return limitExceeded(_that.field0);
      case FontError_OutOfRange() when outOfRange != null:
        return outOfRange(_that.field0);
      case _:
        return null;
    }
  }
}

/// @nodoc

class FontError_InvalidFormat extends FontError {
  const FontError_InvalidFormat(this.field0) : super._();

  @override
  final String field0;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @override
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FontError_InvalidFormatCopyWith<FontError_InvalidFormat> get copyWith =>
      _$FontError_InvalidFormatCopyWithImpl<FontError_InvalidFormat>(
          this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FontError_InvalidFormat &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode => Object.hash(runtimeType, field0);

  @override
  String toString() {
    return 'FontError.invalidFormat(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FontError_InvalidFormatCopyWith<$Res>
    implements $FontErrorCopyWith<$Res> {
  factory $FontError_InvalidFormatCopyWith(FontError_InvalidFormat value,
          $Res Function(FontError_InvalidFormat) _then) =
      _$FontError_InvalidFormatCopyWithImpl;
  @override
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$FontError_InvalidFormatCopyWithImpl<$Res>
    implements $FontError_InvalidFormatCopyWith<$Res> {
  _$FontError_InvalidFormatCopyWithImpl(this._self, this._then);

  final FontError_InvalidFormat _self;
  final $Res Function(FontError_InvalidFormat) _then;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @override
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FontError_InvalidFormat(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

/// @nodoc

class FontError_LimitExceeded extends FontError {
  const FontError_LimitExceeded(this.field0) : super._();

  @override
  final String field0;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @override
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FontError_LimitExceededCopyWith<FontError_LimitExceeded> get copyWith =>
      _$FontError_LimitExceededCopyWithImpl<FontError_LimitExceeded>(
          this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FontError_LimitExceeded &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode => Object.hash(runtimeType, field0);

  @override
  String toString() {
    return 'FontError.limitExceeded(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FontError_LimitExceededCopyWith<$Res>
    implements $FontErrorCopyWith<$Res> {
  factory $FontError_LimitExceededCopyWith(FontError_LimitExceeded value,
          $Res Function(FontError_LimitExceeded) _then) =
      _$FontError_LimitExceededCopyWithImpl;
  @override
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$FontError_LimitExceededCopyWithImpl<$Res>
    implements $FontError_LimitExceededCopyWith<$Res> {
  _$FontError_LimitExceededCopyWithImpl(this._self, this._then);

  final FontError_LimitExceeded _self;
  final $Res Function(FontError_LimitExceeded) _then;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @override
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FontError_LimitExceeded(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

/// @nodoc

class FontError_OutOfRange extends FontError {
  const FontError_OutOfRange(this.field0) : super._();

  @override
  final String field0;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @override
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FontError_OutOfRangeCopyWith<FontError_OutOfRange> get copyWith =>
      _$FontError_OutOfRangeCopyWithImpl<FontError_OutOfRange>(
          this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FontError_OutOfRange &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode => Object.hash(runtimeType, field0);

  @override
  String toString() {
    return 'FontError.outOfRange(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FontError_OutOfRangeCopyWith<$Res>
    implements $FontErrorCopyWith<$Res> {
  factory $FontError_OutOfRangeCopyWith(FontError_OutOfRange value,
          $Res Function(FontError_OutOfRange) _then) =
      _$FontError_OutOfRangeCopyWithImpl;
  @override
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$FontError_OutOfRangeCopyWithImpl<$Res>
    implements $FontError_OutOfRangeCopyWith<$Res> {
  _$FontError_OutOfRangeCopyWithImpl(this._self, this._then);

  final FontError_OutOfRange _self;
  final $Res Function(FontError_OutOfRange) _then;

  /// Create a copy of FontError
  /// with the given fields replaced by the non-null parameter values.
  @override
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FontError_OutOfRange(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

// dart format on
