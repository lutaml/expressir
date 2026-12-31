# frozen_string_literal: true

module Expressir
  module Eval
    # Function and statement interpretation (TODO.sota/02 step 2):
    # ISO 10303-11 ch.13 executable statements over the value model,
    # with the pure builtin functions of ch.15 set A (math/string/
    # aggregate). Instance-aware builtins (TYPEOF, USEDIN, EXISTS over
    # instances) arrive with step 3.
    class Interpreter
      V = Expressir::Eval::Values
      EX = Expressir::Eval::Expression

      # Thrown by RETURN (13.10): carries the value and the environment
      # at the point of return (a procedure's RETURN stops the
      # procedure, not an enclosing function).
      ReturnResult = Struct.new(:value, :env, keyword_init: true)

      def initialize(schema:, population: nil)
        @schema = schema
        @population = population
      end

      def function(name)
        key = name.to_s.safe_downcase
        local = Array(@schema&.functions).find { |f| f.id&.safe_downcase == key }
        return local if local

        TypeResolver.new(@schema).function(name)&.declaration
      end

      def call(name, arguments)
        function = function(name)
        return execute_function(function, arguments) if function

        call_builtin(name, arguments)
      end

      def execute_function(function, arguments)
        function_schema = TypeResolver.schema_of(function) || @schema
        env = Environment.new(schema: function_schema, population: @population,
                              algorithms: [function])
        parameters = Array(function.parameters)
        parameters.each_with_index do |param, index|
          env = env.define(param.id, arguments.fetch(index, V::INDETERMINATE))
        end

        Array(function.variables).each do |variable|
          value = variable.expression ? EX.evaluate(variable.expression, env) : V::INDETERMINATE
          if variable.type
            value = EX.apply_declared_type(value, variable.type, env.schema)
          end
          env = env.define(variable.id, value, type: variable.type)
        end

        result = catch(:eval_return) do
          execute_statements(function, Array(function.statements), env)
          nil
        end
        return finish_function(function, result.value, env) if
          result.is_a?(ReturnResult)

        raise Error, "function '#{function.id}' ended without RETURN (13.10)"
      end

      # The expression type of a function call is its declared return
      # type (13.3): apply it so bounds and TYPEOF identity of the
      # result carry the declaration (15.25 NOTE).
      def finish_function(function, value, env)
        return value if value.nil? || function.return_type.nil?

        EX.apply_declared_type(value, function.return_type, env.schema)
      end

      def execute_statements(owner, statements, env)
        current = env
        Array(statements).each do |statement|
          current = execute_statement(owner, statement, current)
        end
        current
      end

      def execute_statement(owner, statement, env)
        case statement
        when Model::Statements::Null then env
        when Model::Statements::Assignment then execute_assignment(statement, env)
        when Model::Statements::If then execute_if(owner, statement, env)
        when Model::Statements::Case then execute_case(owner, statement, env)
        when Model::Statements::Repeat then execute_repeat(owner, statement, env)
        when Model::Statements::Return
          execute_return(owner, statement, env)
        when Model::Statements::Escape then throw(:eval_escape, env)
        when Model::Statements::Skip then throw(:eval_skip, env)
        when Model::Statements::ProcedureCall
          execute_procedure_call(owner, statement, env)
        when Model::Statements::Alias
          execute_alias(owner, statement, env)
        else
          raise Error, "unsupported statement #{statement.class.name}"
        end
      end

      def execute_return(owner, statement, env)
        if owner.is_a?(Model::Declarations::Procedure) && statement.expression
          raise Error, "RETURN in procedure '#{owner.id}' shall not specify " \
                       "an expression (13.10)"
        end

        value = statement.expression ? EX.evaluate(statement.expression, env) : nil
        throw(:eval_return, ReturnResult.new(value: value, env: env))
      end

      def execute_assignment(statement, env)
        value = EX.evaluate(statement.expression, env)
        LValue.of(statement.ref).write(value, env)
      end

      # 13.2 ALIAS variable_id FOR general_ref {qualifier}; ... END_ALIAS;
      # The alias identifier is implicitly declared as an appropriately
      # typed variable holding the value referenced by the qualified
      # identifier (10.3.1: visible only inside the alias scope). Entity
      # instance values are references, so attribute assignments through
      # the alias reach the instance (13.3); simple and aggregate values
      # are copies. The alias scope is a lexical frame: assignments to
      # the alias identifier update the alias variable only, shadowed
      # outer bindings are restored when the scope ends, and modifications
      # of outer-scope variables or instance attributes persist.
      def execute_alias(owner, statement, env)
        target = EX.evaluate(statement.expression, env)
        declared = EX.declared_type_of(statement.expression, env)&.first
        alias_env = env.push({}).define(statement.id, target, type: declared)
        run_alias_statements(owner, statement.statements, alias_env)
      end

      # Executes an alias body and drops the alias scope on every exit
      # (normal completion, RETURN, or an ESCAPE/SKIP propagating to an
      # enclosing repeat so the alias binding never leaks past END_ALIAS).
      # The body's resulting environment is kept so modifications of
      # outer-scope variables and instance attributes persist.
      def run_alias_statements(owner, statements, alias_env)
        outcome = catch(:eval_return) do
          escaped = catch(:eval_escape) do
            skipped = catch(:eval_skip) do
              [:normal, execute_statements(owner, Array(statements), alias_env)]
            end
            throw(:eval_skip, skipped.drop_frame) unless normal_exit?(skipped)

            skipped
          end
          throw(:eval_escape, escaped.drop_frame) unless normal_exit?(escaped)

          escaped
        end
        if outcome.is_a?(ReturnResult)
          throw(:eval_return,
                ReturnResult.new(value: outcome.value,
                                 env: outcome.env.drop_frame))
        end

        body_env = normal_exit?(outcome) ? outcome.last : alias_env
        body_env.drop_frame
      end

      def normal_exit?(value)
        value.is_a?(Array) && value.first == :normal
      end

      def execute_if(owner, statement, env)
        condition = EX.evaluate(statement.expression, env)
        truth = logical_truth(condition)
        branch = truth == V::LOGICAL_TRUE ? statement.statements : statement.else_statements
        execute_statements(owner, Array(branch), env)
      end

      def execute_case(owner, statement, env)
        selector = EX.evaluate(statement.expression, env)
        action = Array(statement.actions).find do |case_action|
          Array(case_action.labels).any? do |label|
            EX.values_equal?(selector, EX.evaluate(label, env))
          end
        end
        body = action ? action.statement : statement.otherwise_statement
        return env unless body

        execute_statement(owner, body, env)
      end

      def execute_repeat(owner, statement, env)
        if statement.while_expression
          execute_while(owner, statement, env)
        elsif statement.until_expression
          execute_until(owner, statement, env)
        else
          execute_increment(owner, statement, env)
        end
      end

      def execute_while(owner, statement, env)
        escaped = catch(:eval_escape) do
          loop do
            condition = EX.evaluate(statement.while_expression, env)
            break unless logical_truth(condition) == V::LOGICAL_TRUE

            env = execute_statements(owner, Array(statement.statements), env)
          end
          nil
        end
        escaped || env
      end

      def execute_until(owner, statement, env)
        escaped = catch(:eval_escape) do
          loop do
            env = execute_statements(owner, Array(statement.statements), env)
            condition = EX.evaluate(statement.until_expression, env)
            break if logical_truth(condition) == V::LOGICAL_TRUE
          end
          nil
        end
        escaped || env
      end

      def execute_increment(owner, statement, env)
        first = V.unwrap(EX.evaluate(statement.bound1, env))
        last = V.unwrap(EX.evaluate(statement.bound2, env))
        step = statement.increment ? V.unwrap(EX.evaluate(statement.increment, env)) : 1
        raise Error, "repeat increment must not be zero (13.9.1)" if step.zero?

        control = statement.id
        value = first
        current = env
        escaped = catch(:eval_escape) do
          loop do
            break if step.positive? ? value > last : value < last

            iteration_env = current.define(control, value)
            current = catch(:eval_skip) do
              execute_statements(owner, Array(statement.statements),
                                 iteration_env)
            end || iteration_env
            value += step
          end
          nil
        end
        escaped || current
      end

      # 12.4: only true selects the then-branch; unknown/false/indeterminate
      # take the else branch.
      def logical_truth(value)
        return :unknown if value.equal?(V::INDETERMINATE)

        value.is_a?(V::Logical) ? value.value : :unknown
      end

      # ---- procedure call statements (13.8, clause 16 built-ins) ----

      def execute_procedure_call(owner, statement, env)
        name = procedure_name(statement.procedure)
        case name
        when "INSERT" then execute_insert(statement.parameters, env)
        when "REMOVE" then execute_remove(statement.parameters, env)
        else
          found = find_procedure(name, owner)
          unless found
            raise Error, "unknown procedure '#{name}' (13.8)"
          end

          procedure, nested = found
          execute_user_procedure(procedure, statement.parameters, env,
                                 nested: nested)
        end
      end

      def procedure_name(procedure)
        return procedure.id.upcase if procedure.respond_to?(:id)

        raise Error, "unsupported procedure reference #{procedure.class.name}"
      end

      # 13.8: a user-defined procedure call. The declaration is looked
      # up in the enclosing algorithm scopes first (nested procedures
      # can modify outer-scope variables, 9.5.2), then the schema and
      # its REFERENCE interfaces.
      def find_procedure(name, owner)
        key = name.to_s.safe_downcase
        scope = owner
        while scope
          if scope.respond_to?(:procedures)
            nested = Array(scope.procedures).find do |candidate|
              candidate.id&.safe_downcase == key
            end
            return [nested, true] if nested
          end
          scope = enclosing_algorithm(scope)
        end

        local = Array(@schema&.procedures).find do |candidate|
          candidate.id&.safe_downcase == key
        end
        return [local, false] if local

        resolved = TypeResolver.new(@schema).procedure(name)
        return [resolved.declaration, false] if resolved

        nil
      end

      def enclosing_algorithm(scope)
        parent = scope.respond_to?(:parent) ? scope.parent : nil
        return parent if parent.is_a?(Model::Declarations::Function) ||
          parent.is_a?(Model::Declarations::Procedure)

        nil
      end

      # 9.5.2/9.5.3: non-VAR parameters receive the value (changes are
      # local to the procedure); VAR parameters write back to the
      # caller variable, aggregate element or instance attribute. Local
      # variables take their declared type; entity instance mutation
      # through an instance argument is visible to the caller (9.5.1
      # NOTE: instances are assigned by reference).
      def execute_user_procedure(procedure, parameters, env, nested: false)
        actuals = Array(parameters)
        formals = Array(procedure.parameters)
        unless actuals.length == formals.length
          raise Error, "procedure '#{procedure.id}' expects " \
                       "#{formals.length} argument(s), got #{actuals.length} (13.8)"
        end

        procedure_schema = TypeResolver.schema_of(procedure) || @schema
        base_env = if nested
                     env.with_algorithm(procedure)
                   else
                     Environment.new(schema: procedure_schema,
                                     population: @population,
                                     algorithms: [procedure])
                   end
        proc_env = base_env.push({})
        var_bindings = []
        formals.each_with_index do |formal, index|
          actual = actuals[index]
          if formal.var
            lvalue = LValue.of(actual,
                               message: "procedure '#{procedure.id}': VAR " \
                                        "parameter '#{formal.id}' requires a " \
                                        "variable actual (13.8)")
            value = lvalue.read(env)
            var_bindings << [formal, lvalue]
          else
            value = EX.evaluate(actual, env)
          end
          proc_env = proc_env.define(formal.id, value)
        end

        Array(procedure.variables).each do |variable|
          value = variable.expression ? EX.evaluate(variable.expression, proc_env) : V::INDETERMINATE
          if variable.type
            value = EX.apply_declared_type(value, variable.type,
                                           proc_env.schema)
          end
          proc_env = proc_env.define(variable.id, value, type: variable.type)
        end

        result = catch(:eval_return) do
          final_env = execute_statements(procedure,
                                         Array(procedure.statements), proc_env)
          ReturnResult.new(value: nil, env: final_env)
        end
        body_env = result.is_a?(ReturnResult) ? result.env : proc_env

        result_env = nested ? body_env.drop_frame : env
        var_bindings.each do |formal, lvalue|
          final = body_env.lookup(formal.id)
          result_env = lvalue.write(final, result_env)
        end
        result_env
      end

      # 16.1 INSERT (VAR L; E; P): the procedure is not performed when
      # any argument is indeterminate.
      def execute_insert(parameters, env)
        params = procedure_parameters("INSERT", parameters, 3, "16.1")
        target = LValue.of(
          params[0],
          message: "INSERT: the first argument shall be a variable (VAR L, 16.1)",
        )
        list = target.read(env)
        element = EX.evaluate(params[1], env)
        position = EX.evaluate(params[2], env)
        return env if procedure_indeterminate?(list, element, position)

        target.write(env.interpreter.builtins.insert_list(list, element,
                                                          position), env)
      end

      # 16.2 REMOVE (VAR L; P): the procedure is not performed when
      # any argument is indeterminate.
      def execute_remove(parameters, env)
        params = procedure_parameters("REMOVE", parameters, 2, "16.2")
        target = LValue.of(
          params[0],
          message: "REMOVE: the first argument shall be a variable (VAR L, 16.2)",
        )
        list = target.read(env)
        position = EX.evaluate(params[1], env)
        return env if procedure_indeterminate?(list, position)

        target.write(env.interpreter.builtins.remove_from_list(list, position),
                     env)
      end

      def procedure_parameters(name, parameters, count, clause)
        params = Array(parameters)
        return params if params.length == count

        raise Error, "#{name}: expects #{count} argument(s), got " \
                     "#{params.length} (#{clause})"
      end

      def procedure_indeterminate?(*values)
        values.any? { |value| value.equal?(V::INDETERMINATE) }
      end

      # ---- built-in functions (clauses 15/16) ----

      def builtins
        @builtins ||= Builtins.new(schema: @schema, population: @population)
      end

      def call_builtin(name, arguments)
        builtins.call(name, arguments)
      end
    end
  end
end
