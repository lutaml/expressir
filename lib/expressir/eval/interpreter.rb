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

      def initialize(schema:, population: nil)
        @schema = schema
        @population = population
      end

      def function(name)
        key = name.to_s.safe_downcase
        Array(@schema&.functions).find { |f| f.id&.safe_downcase == key }
      end

      def call(name, arguments)
        function = function(name)
        return execute_function(function, arguments) if function

        call_builtin(name, arguments)
      end

      def execute_function(function, arguments)
        env = Environment.new(schema: @schema, population: @population)
        parameters = Array(function.parameters)
        parameters.each_with_index do |param, index|
          env = env.define(param.id, arguments.fetch(index, V::INDETERMINATE))
        end

        Array(function.variables).each do |variable|
          value = variable.expression ? EX.evaluate(variable.expression, env) : V::INDETERMINATE
          env = env.define(variable.id, value)
        end

        result = catch(:eval_return) do
          execute_statements(function, Array(function.statements), env)
          nil
        end
        return result.first if result.is_a?(Array) && result.size == 1
        return result unless result.nil?

        raise Error, "function '#{function.id}' ended without RETURN (13.7)"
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
        when Model::Statements::Return then throw(:eval_return, [evaluate_return(statement, env)])
        when Model::Statements::Escape then throw(:eval_escape, env)
        when Model::Statements::Skip then throw(:eval_skip, env)
        when Model::Statements::ProcedureCall
          execute_procedure_call(statement, env)
        when Model::Statements::Alias
          raise Error, "ALIAS statements arrive with TODO.sota/02 step 3+"
        else
          raise Error, "unsupported statement #{statement.class.name}"
        end
      end

      def evaluate_return(statement, env)
        statement.expression ? EX.evaluate(statement.expression, env) : nil
      end

      def execute_assignment(statement, env)
        value = EX.evaluate(statement.expression, env)
        target = statement.ref
        case target
        when Model::References::SimpleReference
          env.define(target.id, value)
        when Model::References::IndexReference
          execute_indexed_assignment(target, value, env)
        else
          raise Error, "assignment to instance attributes requires a " \
                       "population (step 3)"
        end
      end

      def execute_indexed_assignment(target, value, env)
        raise Error, "aggregate element assignment expects one index" if target.index2

        base = target.ref
        unless base.is_a?(Model::References::SimpleReference)
          raise Error, "nested indexed assignment requires a population (step 3)"
        end

        aggregate = env.lookup(base.id)
        unless aggregate.is_a?(V::Aggregate)
          raise Error, "indexed assignment requires an aggregate variable"
        end

        index = EX.evaluate(target.index1, env) - 1
        elements = aggregate.elements.dup
        elements[index] = value
        env.define(base.id, V::Aggregate.of(aggregate.kind, elements))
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
        first = EX.evaluate(statement.bound1, env)
        last = EX.evaluate(statement.bound2, env)
        step = statement.increment ? EX.evaluate(statement.increment, env) : 1
        raise Error, "repeat increment must not be zero (13.6.1)" if step.zero?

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

      def execute_procedure_call(statement, env)
        name = procedure_name(statement.procedure)
        case name
        when "INSERT" then execute_insert(statement.parameters, env)
        when "REMOVE" then execute_remove(statement.parameters, env)
        else
          raise Error, "user-defined procedure '#{name}' is not evaluated " \
                       "(only the built-in INSERT and REMOVE, clause 16)"
        end
      end

      def procedure_name(procedure)
        return procedure.id.upcase if procedure.respond_to?(:id)

        raise Error, "unsupported procedure reference #{procedure.class.name}"
      end

      # 16.1 INSERT (VAR L; E; P): the procedure is not performed when
      # any argument is indeterminate.
      def execute_insert(parameters, env)
        params = procedure_parameters("INSERT", parameters, 3, "16.1")
        target = variable_reference("INSERT", params[0], "16.1")
        list = EX.evaluate(target, env)
        element = EX.evaluate(params[1], env)
        position = EX.evaluate(params[2], env)
        return env if procedure_indeterminate?(list, element, position)

        env.define(target.id, builtins.insert_list(list, element, position))
      end

      # 16.2 REMOVE (VAR L; P): the procedure is not performed when
      # any argument is indeterminate.
      def execute_remove(parameters, env)
        params = procedure_parameters("REMOVE", parameters, 2, "16.2")
        target = variable_reference("REMOVE", params[0], "16.2")
        list = EX.evaluate(target, env)
        position = EX.evaluate(params[1], env)
        return env if procedure_indeterminate?(list, position)

        env.define(target.id, builtins.remove_from_list(list, position))
      end

      def procedure_parameters(name, parameters, count, clause)
        params = Array(parameters)
        return params if params.length == count

        raise Error, "#{name}: expects #{count} argument(s), got " \
                     "#{params.length} (#{clause})"
      end

      def variable_reference(name, parameter, clause)
        return parameter if parameter.is_a?(Model::References::SimpleReference)

        raise Error, "#{name}: the first argument shall be a variable " \
                     "(VAR L, #{clause})"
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
